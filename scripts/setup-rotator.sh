#!/bin/bash
# Create (or update) a locked-down `sbx --cloud schedule` that rotates your
# hermes-signal cloud sandbox whenever its root sbx/shell DHI image updates.
#
# Runs in a separate ephemeral `shell` sandbox in your own Docker Sandboxes
# account (no LLM, no Signal access, strict egress allowlist) so your Hermes
# sandbox never holds Docker Cloud credentials.
#
# Usage:
#   scripts/setup-rotator.sh [options]
#   curl -fsSL https://raw.githubusercontent.com/mcavage/hermes-signal/main/scripts/setup-rotator.sh | bash -s -- [options]
#
# Options (all have sensible defaults):
#   --name NAME             Sandbox name to rotate (default: hermes-signal)
#   --volume VOL            Cloud volume name, or "none" (default: hermes-data)
#   --type SHAPE            Cloud shape (default: included)
#   --ttl TTL               Sandbox TTL (default: none)
#   --kit REF               Kit reference (default: mcavage/hermes-signal:latest)
#   --mixin REF             Additional sbx mixin kit to preserve on recreate (repeatable)
#   --kit-arg KEY=VAL       Kit arg to preserve on recreate (repeatable)
#   --allow-network HOST    Extra host[:port] to allow on the recreated sandbox (repeatable)
#   --static-mcp SERVER     Cloud MCP server(s) to preserve on recreate (repeatable or comma-separated)
#   --schedule-name NAME    Schedule name (default: rotate-<name>)
#   --time HH:MM            Daily rotation time in 24h format (default: 01:00;
#                           set 30 min after hermes-signal.autoUpdateTime)
#   --cron EXPR             Override 5-field cron expression directly
#   --timezone TZ           IANA timezone (default: America/Los_Angeles)
#   --script-ref REF        Git branch/tag/SHA for rotate-cloud-sandbox.sh (default: main)
#   --dry-run               Print the sbx command without running it
#
# Auth (for the scheduled runner; prompted if unset and interactive):
#   DOCKER_USERNAME         Docker username
#   DOCKER_PAT              Docker Personal Access Token
set -euo pipefail

SANDBOX_NAME="${SANDBOX_NAME:-hermes-signal}"
SANDBOX_VOLUME="${SANDBOX_VOLUME:-hermes-data}"
SANDBOX_TYPE="${SANDBOX_TYPE:-included}"
SANDBOX_TTL="${SANDBOX_TTL:-none}"
SANDBOX_KIT="${SANDBOX_KIT:-mcavage/hermes-signal:latest}"
SCHEDULE_NAME=""
ROTATE_TIME="01:00"
CRON_EXPR=""
TIMEZONE="${HERMES_KIT_AUTOUPDATE_TZ:-America/Los_Angeles}"
# Pin rotator script to this repo's exact git commit SHA when run from a
# hermes-signal checkout so scheduled runs never pull an unrelated repo's SHA.
if [ -n "${ROTATE_SCRIPT_REF:-}" ]; then
  SCRIPT_REF="$ROTATE_SCRIPT_REF"
elif git rev-parse --verify HEAD >/dev/null 2>&1 \
     && git remote get-url origin 2>/dev/null | grep -q 'hermes-signal'; then
  SCRIPT_REF="$(git rev-parse HEAD)"
else
  SCRIPT_REF="main"
fi
DRY_RUN=0
OPTIONAL=0
KIT_ARGS=()
ALLOW_NETWORK=()
STATIC_MCP=()
MIXINS=()
DETECTED_USER_SRC=""

die() { echo "setup-rotator: $*" >&2; exit 1; }

# Auto-detect the signed-in Docker username from ~/.docker/config.json or
# Docker's credential helpers. Deliberately does NOT auto-grab a Docker Desktop
# CLI PAT (those are repo-scoped and lack `sandbox:use`); the rotator should
# receive a least-privilege PAT with "No repository access" + "Allow Cloud Sandboxes access".
detect_docker_user() {
  command -v python3 >/dev/null 2>&1 || return 0
  local cfg="${DOCKER_CONFIG:-$HOME/.docker}/config.json"
  local out u="" src=""
  out="$(python3 -I - "$cfg" <<'PY' 2>/dev/null || true
import base64, json, os, shutil, subprocess, sys

cfg_path = sys.argv[1]
cfg = {}
if os.path.isfile(cfg_path):
    try:
        cfg = json.load(open(cfg_path))
    except Exception:
        cfg = {}

extra_dirs = [
    "/usr/local/bin",
    "/opt/homebrew/bin",
    os.path.expanduser("~/.docker/bin"),
    "/Applications/Docker.app/Contents/Resources/bin",
]
search_path = os.environ.get("PATH", "") + ":" + ":".join(extra_dirs)

def find_helper(store):
    return shutil.which(f"docker-credential-{store}", path=search_path) if store else None

servers = [
    "https://index.docker.io/v1/",
    "https://index.docker.io/v1/access-token",
    "https://index.docker.io/v1/refresh-token",
    "docker.io",
    "dhi.io",
]
cred_helpers = cfg.get("credHelpers") or {}
default_store = cfg.get("credsStore") or ""
stores = []
for st in [default_store, "desktop", "osxkeychain", "secretservice", "pass", "wincred"]:
    if st and st not in stores:
        stores.append(st)

for srv in servers:
    st_list = ([cred_helpers[srv]] if srv in cred_helpers else []) + stores
    for st in st_list:
        helper = find_helper(st)
        if not helper:
            continue
        p = subprocess.run([helper, "get"], input=srv + "\n", text=True, capture_output=True)
        if p.returncode == 0 and p.stdout.strip():
            try:
                u = (json.loads(p.stdout).get("Username") or "").strip()
                if u:
                    print(u)
                    print(f"docker-credential-{st}")
                    raise SystemExit(0)
            except Exception:
                pass

auths = cfg.get("auths") or {}
for srv in servers + list(auths.keys()):
    entry = auths.get(srv)
    if not isinstance(entry, dict):
        continue
    auth = entry.get("auth") or ""
    if auth:
        try:
            raw = base64.b64decode(auth).decode("utf-8", errors="ignore")
            if ":" in raw:
                u = raw.split(":", 1)[0].strip()
                if u:
                    print(u)
                    print(cfg_path)
                    raise SystemExit(0)
        except Exception:
            pass
PY
)"
  {
    IFS= read -r u || true
    IFS= read -r src || true
  } <<<"$out"
  if [ -z "${DOCKER_USERNAME:-}" ] && [ -n "$u" ]; then
    DOCKER_USERNAME="$u"
    DETECTED_USER_SRC="$src"
  fi
  # macOS fallback (works even with standalone `sbx` and no Docker Desktop /
  # docker-credential-* installed; metadata-only lookup, never prompts Keychain).
  if [ -z "${DOCKER_USERNAME:-}" ] && command -v security >/dev/null 2>&1; then
    u="$(security find-internet-password -s index.docker.io 2>/dev/null \
      | sed -n 's/^[[:space:]]*"acct"<blob>="\([^"]*\)"/\1/p' | head -n1 || true)"
    if [ -n "$u" ]; then
      DOCKER_USERNAME="$u"
      DETECTED_USER_SRC="macOS Keychain (index.docker.io)"
    fi
  fi
}

while [ "$#" -gt 0 ]; do
  case "$1" in
    --name)          SANDBOX_NAME="${2:?--name requires a value}"; shift 2 ;;
    --volume)        SANDBOX_VOLUME="${2:?--volume requires a value}"; shift 2 ;;
    --no-volume)     SANDBOX_VOLUME="none"; shift ;;
    --type)          SANDBOX_TYPE="${2:?--type requires a value}"; shift 2 ;;
    --ttl)           SANDBOX_TTL="${2:?--ttl requires a value}"; shift 2 ;;
    --kit)           SANDBOX_KIT="${2:?--kit requires a value}"; shift 2 ;;
    --mixin)         MIXINS+=("${2:?--mixin requires a kit reference}"); shift 2 ;;
    --kit-arg)       KIT_ARGS+=("${2:?--kit-arg requires KEY=VAL}"); shift 2 ;;
    --allow-network) ALLOW_NETWORK+=("${2:?--allow-network requires a host}"); shift 2 ;;
    --static-mcp)    STATIC_MCP+=("${2:?--static-mcp requires server name(s)}"); shift 2 ;;
    --schedule-name) SCHEDULE_NAME="${2:?--schedule-name requires a value}"; shift 2 ;;
    --time)          ROTATE_TIME="${2:?--time requires HH:MM}"; shift 2 ;;
    --cron)          CRON_EXPR="${2:?--cron requires a 5-field cron expression}"; shift 2 ;;
    --timezone|--tz) TIMEZONE="${2:?--timezone requires an IANA timezone}"; shift 2 ;;
    --script-ref)    SCRIPT_REF="${2:?--script-ref requires a git ref}"; shift 2 ;;
    --optional)      OPTIONAL=1; shift ;;
    --dry-run)       DRY_RUN=1; shift ;;
    -h|--help)
      sed -n '2,31p' "$0" | sed 's/^# \{0,1\}//'
      exit 0 ;;
    *) die "unknown option: $1 (see --help)" ;;
  esac
done

[ -n "$SCHEDULE_NAME" ] || SCHEDULE_NAME="rotate-${SANDBOX_NAME}"

if [ -z "$CRON_EXPR" ]; then
  [[ "$ROTATE_TIME" =~ ^([01][0-9]|2[0-3]):([0-5][0-9])$ ]] \
    || die "--time must be 24-hour HH:MM (got '$ROTATE_TIME')"
  CRON_EXPR="$((10#${BASH_REMATCH[2]})) $((10#${BASH_REMATCH[1]})) * * *"
fi

detect_docker_user

if [ "$DRY_RUN" != 1 ]; then
  command -v sbx >/dev/null 2>&1 || die "sbx CLI not found (install from https://docs.docker.com/sandboxes-cli/install/)"
  if [ -z "${DOCKER_USERNAME:-}" ] || [ -z "${DOCKER_PAT:-}" ]; then
    if [ -r /dev/tty ] && [ -w /dev/tty ]; then
      echo
      echo "Setting up nightly root-VM rotation schedule ('$SCHEDULE_NAME' at $ROTATE_TIME $TIMEZONE)."
      echo "  Scope: \"Read-only\" (repo) + \"Allow Cloud Sandboxes access\" (sandbox:use)"
      [ -n "${DOCKER_USERNAME:-}" ] && echo "  Docker username: ${DOCKER_USERNAME} (detected from ${DETECTED_USER_SRC:-env})"
      pat_url="https://app.docker.com/settings/personal-access-tokens"
      opener=""
      if command -v open >/dev/null 2>&1; then opener="open"
      elif command -v xdg-open >/dev/null 2>&1; then opener="xdg-open"
      fi
      if [ -n "$opener" ]; then
        read -r -p "  Open $pat_url in your browser to create one? [Y/n] " open_ans </dev/tty
        case "${open_ans:-y}" in
          n|N|no|NO) ;;
          *) "$opener" "$pat_url" >/dev/null 2>&1 || true ;;
        esac
      else
        echo "  Create one at: $pat_url"
      fi
      [ "$OPTIONAL" = 1 ] && echo "  Press Enter with an empty token to skip for now."
      if [ -z "${DOCKER_USERNAME:-}" ]; then
        read -r -p "  Docker username: " DOCKER_USERNAME </dev/tty
      fi
      if [ -n "${DOCKER_USERNAME:-}" ] && [ -z "${DOCKER_PAT:-}" ]; then
        read -r -s -p "  Docker PAT (dckr_pat_...): " DOCKER_PAT </dev/tty
        echo >/dev/tty
      fi
    elif [ "$OPTIONAL" = 1 ]; then
      echo "Skipping rotator schedule (no TTY and DOCKER_PAT not set)."
      echo "Set it up anytime with: curl -fsSL https://raw.githubusercontent.com/mcavage/hermes-signal/main/scripts/setup-rotator.sh | bash"
      exit 0
    else
      die "set DOCKER_USERNAME and DOCKER_PAT (with sandbox:use scope) in the environment for non-interactive setup"
    fi
  fi
  if [ -z "${DOCKER_USERNAME:-}" ] || [ -z "${DOCKER_PAT:-}" ]; then
    if [ "$OPTIONAL" = 1 ]; then
      echo "Skipped rotator schedule (run scripts/setup-rotator.sh anytime to enable it)."
      exit 0
    fi
    die "DOCKER_USERNAME and DOCKER_PAT are required"
  fi
fi

# Build a minimal 0600 env file containing only credentials + non-default overrides.
umask 077
envfile="$(mktemp /tmp/hermes-rotate-env.XXXXXX)"
trap 'rm -f "$envfile"' EXIT
{
  printf 'DOCKER_USERNAME=%s\n' "${DOCKER_USERNAME:-<your-docker-username>}"
  if [ "$DRY_RUN" = 1 ]; then
    if [ -n "${DOCKER_PAT:-}" ]; then
      printf 'DOCKER_PAT=<redacted; from env>\n'
    else
      printf 'DOCKER_PAT=<sandbox:use PAT>\n'
    fi
  else
    printf 'DOCKER_PAT=%s\n' "${DOCKER_PAT}"
  fi
  [ "$SANDBOX_NAME"   != "hermes-signal" ]                  && printf 'SANDBOX_NAME=%s\n' "$SANDBOX_NAME"
  [ "$SANDBOX_VOLUME" != "hermes-data" ]                  && printf 'SANDBOX_VOLUME=%s\n' "$SANDBOX_VOLUME"
  [ "$SANDBOX_TYPE"   != "included" ]                     && printf 'SANDBOX_TYPE=%s\n' "$SANDBOX_TYPE"
  [ "$SANDBOX_TTL"    != "none" ]                         && printf 'SANDBOX_TTL=%s\n' "$SANDBOX_TTL"
  [ "$SANDBOX_KIT"    != "mcavage/hermes-signal:latest" ] && printf 'SANDBOX_KIT=%s\n' "$SANDBOX_KIT"
  if [ "${#KIT_ARGS[@]}" -gt 0 ]; then
    printf 'SANDBOX_KIT_ARGS=%s\n' "${KIT_ARGS[*]}"
  fi
  if [ "${#ALLOW_NETWORK[@]}" -gt 0 ]; then
    printf 'SANDBOX_ALLOW_NETWORK=%s\n' "${ALLOW_NETWORK[*]}"
  fi
  if [ "${#MIXINS[@]}" -gt 0 ]; then
    printf 'SANDBOX_MIXINS=%s\n' "${MIXINS[*]}"
  fi
  if [ "${#STATIC_MCP[@]}" -gt 0 ]; then
    printf 'SANDBOX_STATIC_MCP=%s\n' "${STATIC_MCP[*]}"
  fi
} > "$envfile"

SCRIPT_URL="https://raw.githubusercontent.com/mcavage/hermes-signal/${SCRIPT_REF}/scripts/rotate-cloud-sandbox.sh"

# Derive required registry + CDN redirect hosts for any OCI kit/mixin ref so
# adding a mixin from ghcr.io, quay.io, gcr.io, *.pkg.dev, ECR, or a custom
# registry never breaks the rotator's egress allowlist.
registry_hosts_for_ref() {
  local ref="${1#oci://}" first reg
  ref="${ref%%@*}"
  first="${ref%%/*}"
  if [[ "$ref" != */* ]]; then
    reg="docker.io"
  elif [[ "$first" == *.* ]] || [[ "$first" == *:* ]] || [ "$first" = "localhost" ]; then
    reg="$first"
  else
    reg="docker.io"
  fi
  case "$reg" in
    docker.io|index.docker.io|registry-1.docker.io|registry.hub.docker.com)
      printf '%s\n' "*.docker.io:443" registry.hub.docker.com:443 \
        production.cloudflare.docker.com:443 production.cloudfront.docker.com:443 \
        "*.r2.cloudflarestorage.com:443"
      ;;
    ghcr.io)
      printf '%s\n' ghcr.io:443 pkg-containers.githubusercontent.com:443
      ;;
    quay.io)
      printf '%s\n' quay.io:443 cdn.quay.io:443 cdn01.quay.io:443 cdn02.quay.io:443
      ;;
    gcr.io|*.gcr.io|*.pkg.dev)
      printf '%s\n' "${reg}:443" storage.googleapis.com:443
      ;;
    public.ecr.aws|*.ecr.*.amazonaws.com)
      printf '%s\n' "${reg}:443" "*.amazonaws.com:443"
      ;;
    *)
      if [[ "$reg" == *:* ]]; then
        printf '%s\n' "$reg"
      else
        printf '%s\n' "${reg}:443"
      fi
      ;;
  esac
}

ALLOWED_HOSTS=(
  raw.githubusercontent.com:443
  github.com:443
  objects.githubusercontent.com:443
  release-assets.githubusercontent.com:443
  "*.docker.com:443"
  "*.sandboxes-cloud.docker.com:443"
  "*.sandboxes.docker.com:443"
  "*.docker.io:443"
  registry.hub.docker.com:443
  production.cloudflare.docker.com:443
  production.cloudfront.docker.com:443
  "*.r2.cloudflarestorage.com:443"
)

add_allowed_host() {
  local h="$1" existing
  [ -n "$h" ] || return 0
  for existing in "${ALLOWED_HOSTS[@]}"; do
    [ "$existing" = "$h" ] && return 0
  done
  ALLOWED_HOSTS+=("$h")
}

while IFS= read -r h; do
  add_allowed_host "$h"
done < <(registry_hosts_for_ref "$SANDBOX_KIT")

if [ "${#MIXINS[@]}" -gt 0 ]; then
  # Composed mixins trigger client-side template blob upload to cloud storage.
  add_allowed_host "*.amazonaws.com:443"
  for mx in "${MIXINS[@]}"; do
    while IFS= read -r h; do
      add_allowed_host "$h"
    done < <(registry_hosts_for_ref "$mx")
  done
fi

common_args=(
  --name "$SCHEDULE_NAME"
  --description "Rotate $SANDBOX_NAME when its root sbx/shell DHI image updates"
  --cron "$CRON_EXPR"
  --timezone "$TIMEZONE"
  --enabled=true
  --type micro
  --env-file "$envfile"
)
for host in "${ALLOWED_HOSTS[@]}"; do
  common_args+=(--allow-network "$host")
done
# Download the complete script to a temp file before executing (never `curl | bash`,
# where `sbx --cloud exec` would consume the remaining script from stdin!).
common_args+=(--command "tmp=\$(mktemp /tmp/rotate.XXXXXX.sh) && curl -fsSL ${SCRIPT_URL} -o \"\$tmp\" && bash \"\$tmp\"; rc=\$?; rm -f \"\$tmp\"; exit \$rc")

if [ "$DRY_RUN" = 1 ]; then
  echo "Env file contents:"
  sed 's/^/  /' "$envfile"
  echo
  printf 'sbx --cloud schedule create shell'
  printf ' %q' "${common_args[@]}"
  echo
  exit 0
fi

# Update if a schedule with the same name already exists; otherwise create it.
existing_id=""
if sbx --cloud schedule ls --json >/dev/null 2>&1; then
  existing_id="$(sbx --cloud schedule ls --json 2>/dev/null \
    | python3 -I -c '
import json, sys
name = sys.argv[1]
data = json.load(sys.stdin)
items = data if isinstance(data, list) else data.get("schedules", data.get("items", []))
for s in items:
    if isinstance(s, dict) and s.get("name") == name:
        print(s.get("id", ""))
        break
' "$SCHEDULE_NAME" 2>/dev/null || true)"
fi

if [ -n "$existing_id" ]; then
  echo "Updating existing schedule '$SCHEDULE_NAME' ($existing_id) ..."
  sbx --cloud schedule update "$existing_id" shell "${common_args[@]}"
  sched_id="$existing_id"
else
  echo "Creating schedule '$SCHEDULE_NAME' (cron: '$CRON_EXPR' $TIMEZONE) ..."
  sbx --cloud schedule create shell "${common_args[@]}"
  sched_id="$(sbx --cloud schedule ls --json 2>/dev/null \
    | python3 -I -c '
import json, sys
name = sys.argv[1]
data = json.load(sys.stdin)
items = data if isinstance(data, list) else data.get("schedules", data.get("items", []))
for s in items:
    if isinstance(s, dict) and s.get("name") == name:
        print(s.get("id", ""))
        break
' "$SCHEDULE_NAME" 2>/dev/null || true)"
fi

echo
echo "Rotator schedule '$SCHEDULE_NAME' configured${sched_id:+ ($sched_id)}."
echo "  Target sandbox: $SANDBOX_NAME (volume: $SANDBOX_VOLUME, type: $SANDBOX_TYPE, ttl: $SANDBOX_TTL)"
echo "  Cadence:        cron '$CRON_EXPR' ($TIMEZONE)"
echo "  Script ref:     $SCRIPT_REF"
if [ -n "${sched_id:-}" ]; then
  echo "  Test now:       sbx --cloud schedule run $sched_id"
  echo "  Inspect runs:   sbx --cloud schedule runs $sched_id"
else
  echo "  List schedules: sbx --cloud schedule ls"
fi
