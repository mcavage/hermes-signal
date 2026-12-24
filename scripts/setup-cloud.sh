#!/bin/bash
# One-command setup for a 24/7 hermes-signal Cloud Sandbox + nightly root-VM
# rotation schedule.
#
# Runs in clear steps:
#   1. Preflight checks (sbx CLI, cloud login, flags, rotator PAT if enabled)
#   2. Persistent cloud volume + cloud sandbox launch
#   3. Wait for DHI containers to pull and start (`hermes-containers ensure`)
#   4. Verify lockdown & health (`hermes-signal doctor`, quiet summary)
#   5. Configure nightly root-VM rotator schedule (unless --no-rotator)
#
# Usage:
#   scripts/setup-cloud.sh [options]
#   curl -fsSL https://raw.githubusercontent.com/mcavage/hermes-signal/main/scripts/setup-cloud.sh | bash -s -- [options]
#
# Options (all have sensible defaults):
#   --name NAME           Sandbox name (default: hermes-signal)
#   --volume VOL          Persistent cloud volume name, or "none" (default: hermes-data)
#   --type SHAPE          Cloud shape (default: included; or micro/small/medium/large/xl)
#   --ttl TTL             Sandbox TTL (default: none)
#   --kit REF             Kit reference (default: mcavage/hermes-signal:latest)
#   --mixin REF           Additional sbx mixin kit to compose (e.g. mcavage/hermes-signal-wrangler:latest; repeatable)
#   --allow-network HOST  Extra host[:port] the sandbox may reach (repeatable). Some
#                         organizations only accept a sandbox's own rules at create
#   --static-mcp SERVER   Cloud MCP server(s) to attach (e.g. cloudflare; repeatable or comma-separated)
#   --browser MODE        Browser mode: chromium (default) | lightpanda | false
#   --no-browser          Disable the browser container (alias for --browser false)
#   --signal-mode MODE    note-to-self (default) | all
#   --skills-repo URL     Optional agentskills.io Git repo URL
#   --skills-ref REF      Optional branch/tag for --skills-repo
#   --update-time HH:MM   Daily container auto-update time, 24h (default: 00:30)
#   --update-tz TZ        IANA timezone for updates (default: America/Los_Angeles)
#   --no-rotator          Skip setting up the nightly root-VM rotator schedule
#                         (enabled by default, 30 min after --update-time)
#   --no-wait             Return after sandbox create without waiting for containers/doctor
#   --dry-run             Print commands without executing
set -euo pipefail

SANDBOX_NAME="${SANDBOX_NAME:-hermes-signal}"
SANDBOX_VOLUME="${SANDBOX_VOLUME:-hermes-data}"
SANDBOX_TYPE="${SANDBOX_TYPE:-included}"
SANDBOX_TTL="${SANDBOX_TTL:-none}"
SANDBOX_KIT="${SANDBOX_KIT:-mcavage/hermes-signal:latest}"
BROWSER="true"
SIGNAL_MODE="note-to-self"
SKILLS_REPO=""
SKILLS_REF=""
UPDATE_TIME="00:30"
UPDATE_TZ="America/Los_Angeles"
ALLOW_NETWORK=()
STATIC_MCP=()
MIXINS=()
WITH_ROTATOR=1
ROTATOR_EXPLICIT=0
WAIT_READY=1
DRY_RUN=0
DETECTED_USER_SRC=""

die()  { echo "setup-cloud: $*" >&2; exit 1; }
step() { printf '\n[%s/%s] %s\n' "$1" "$2" "$3"; }
ok()   { printf '  ✓ %s\n' "$*"; }
note() { printf '  • %s\n' "$*"; }

# Auto-detect the signed-in Docker username from ~/.docker/config.json, Docker
# credential helpers, or macOS Keychain (metadata-only, never triggers a popup).
detect_docker_user() {
  local cfg="${DOCKER_CONFIG:-$HOME/.docker}/config.json"
  local out u="" src=""
  if command -v python3 >/dev/null 2>&1; then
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
  fi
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
    --name)           SANDBOX_NAME="${2:?--name requires a value}"; shift 2 ;;
    --volume)         SANDBOX_VOLUME="${2:?--volume requires a value}"; shift 2 ;;
    --no-volume)      SANDBOX_VOLUME="none"; shift ;;
    --type)           SANDBOX_TYPE="${2:?--type requires a value}"; shift 2 ;;
    --ttl)            SANDBOX_TTL="${2:?--ttl requires a value}"; shift 2 ;;
    --kit)            SANDBOX_KIT="${2:?--kit requires a value}"; shift 2 ;;
    --mixin)          MIXINS+=("${2:?--mixin requires a kit reference}"); shift 2 ;;
    --allow-network)  ALLOW_NETWORK+=("${2:?--allow-network requires a host}"); shift 2 ;;
    --static-mcp)     STATIC_MCP+=("${2:?--static-mcp requires server name(s)}"); shift 2 ;;
    --browser)        BROWSER="${2:?--browser requires chromium|lightpanda|false}"; shift 2 ;;
    --no-browser)     BROWSER="false"; shift ;;
    --signal-mode)    SIGNAL_MODE="${2:?--signal-mode requires note-to-self|all}"; shift 2 ;;
    --skills-repo)    SKILLS_REPO="${2:?--skills-repo requires a URL}"; shift 2 ;;
    --skills-ref)     SKILLS_REF="${2:?--skills-ref requires a ref}"; shift 2 ;;
    --update-time)    UPDATE_TIME="${2:?--update-time requires HH:MM}"; shift 2 ;;
    --update-tz|--tz) UPDATE_TZ="${2:?--update-tz requires an IANA timezone}"; shift 2 ;;
    --with-rotator)   WITH_ROTATOR=1; ROTATOR_EXPLICIT=1; shift ;;
    --no-rotator)     WITH_ROTATOR=0; shift ;;
    --no-wait)        WAIT_READY=0; shift ;;
    --dry-run)        DRY_RUN=1; shift ;;
    -h|--help)
      sed -n '2,33p' "$0" | sed 's/^# \{0,1\}//'
      exit 0 ;;
    *) die "unknown option: $1 (see --help)" ;;
  esac
done

case "$BROWSER" in
  true|chromium|lightpanda|false) ;;
  *) die "--browser must be 'chromium', 'lightpanda', or 'false' (got '$BROWSER')" ;;
esac

case "$SIGNAL_MODE" in
  note-to-self|all) ;;
  *) die "--signal-mode must be 'note-to-self' or 'all' (got '$SIGNAL_MODE')" ;;
esac

[[ "$UPDATE_TIME" =~ ^([01][0-9]|2[0-3]):([0-5][0-9])$ ]] \
  || die "--update-time must be 24-hour HH:MM (got '$UPDATE_TIME')"
up_h=$((10#${BASH_REMATCH[1]}))
up_m=$((10#${BASH_REMATCH[2]}))
rot_total=$(( (up_h * 60 + up_m + 30) % 1440 ))
ROTATE_TIME="$(printf '%02d:%02d' $((rot_total / 60)) $((rot_total % 60)))"

# --- Preflight: validate everything BEFORE provisioning ---
printf '\n==> Preflight checks\n'
if [ "$DRY_RUN" != 1 ]; then
  command -v sbx >/dev/null 2>&1 || die "sbx CLI not found (install from https://docs.docker.com/sandboxes-cli/install/)"
  sbx --cloud ls >/dev/null 2>&1 || die "not signed in to Docker Cloud Sandboxes (run: sbx login)"
  ok "sbx CLI & cloud login verified"
else
  note "dry-run mode (no cloud resources will be created)"
fi

if [ "$WITH_ROTATOR" = 1 ]; then
  detect_docker_user
  if [ "$DRY_RUN" != 1 ]; then
    if [ -z "${DOCKER_USERNAME:-}" ] || [ -z "${DOCKER_PAT:-}" ]; then
      if [ -r /dev/tty ] && [ -w /dev/tty ]; then
        note "Nightly root-VM rotator ('rotate-${SANDBOX_NAME}' at ${ROTATE_TIME} ${UPDATE_TZ}) needs a Docker PAT."
        note "Scope: \"Read-only\" (repo) + \"Allow Cloud Sandboxes access\" (sandbox:use)"
        [ -n "${DOCKER_USERNAME:-}" ] && ok "Docker username: ${DOCKER_USERNAME} (${DETECTED_USER_SRC:-env})"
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
          note "Create one at: $pat_url"
        fi
        [ "$ROTATOR_EXPLICIT" = 0 ] && note "Press Enter with an empty token to skip the rotator and still create the sandbox."
        if [ -z "${DOCKER_USERNAME:-}" ]; then
          read -r -p "  Docker username: " DOCKER_USERNAME </dev/tty
        fi
        if [ -n "${DOCKER_USERNAME:-}" ] && [ -z "${DOCKER_PAT:-}" ]; then
          read -r -s -p "  Docker PAT (dckr_pat_...): " DOCKER_PAT </dev/tty
          echo >/dev/tty
        fi
      elif [ "$ROTATOR_EXPLICIT" = 1 ]; then
        die "set DOCKER_USERNAME and DOCKER_PAT (with sandbox:use scope) in the environment for non-interactive --with-rotator"
      fi
      if [ -z "${DOCKER_USERNAME:-}" ] || [ -z "${DOCKER_PAT:-}" ]; then
        if [ "$ROTATOR_EXPLICIT" = 1 ]; then
          die "DOCKER_USERNAME and DOCKER_PAT are required for --with-rotator"
        fi
        note "Skipping nightly rotator (run scripts/setup-rotator.sh anytime to enable it)"
        WITH_ROTATOR=0
      else
        ok "rotator credentials ready (${DOCKER_USERNAME})"
      fi
    else
      ok "rotator credentials ready (${DOCKER_USERNAME})"
    fi
  fi
fi

# Compute exact step count now that WITH_ROTATOR & WAIT_READY are settled.
TOTAL=1
[ "$WAIT_READY" = 1 ]   && TOTAL=$((TOTAL + 2))
[ "$WITH_ROTATOR" = 1 ] && TOTAL=$((TOTAL + 1))
CUR=0

KIT_ARGS=()
[ "$BROWSER"     != "true" ]                && KIT_ARGS+=("hermes-signal.browser=${BROWSER}")
[ "$SIGNAL_MODE" != "note-to-self" ]        && KIT_ARGS+=("hermes-signal.signalMode=${SIGNAL_MODE}")
[ -n "$SKILLS_REPO" ]                       && KIT_ARGS+=("hermes-signal.skillsRepo=${SKILLS_REPO}")
[ -n "$SKILLS_REF" ]                        && KIT_ARGS+=("hermes-signal.skillsRef=${SKILLS_REF}")
[ "$UPDATE_TIME" != "00:30" ]               && KIT_ARGS+=("hermes-signal.autoUpdateTime=${UPDATE_TIME}")
[ "$UPDATE_TZ"   != "America/Los_Angeles" ] && KIT_ARGS+=("hermes-signal.autoUpdateTz=${UPDATE_TZ}")

# --- Step 2: Volume + Sandbox ---
CUR=$((CUR + 1))
step "$CUR" "$TOTAL" "Provisioning cloud sandbox '$SANDBOX_NAME' ($SANDBOX_TYPE)"
if [ -n "$SANDBOX_VOLUME" ] && [ "$SANDBOX_VOLUME" != "none" ]; then
  if [ "$DRY_RUN" = 1 ]; then
    echo "  sbx --cloud volume create $SANDBOX_VOLUME   # (skipped if it already exists)"
  elif ! sbx --cloud volume inspect "$SANDBOX_VOLUME" >/dev/null 2>&1; then
    sbx --cloud volume create "$SANDBOX_VOLUME" >/dev/null
    ok "created persistent cloud volume '$SANDBOX_VOLUME'"
  else
    ok "reusing existing cloud volume '$SANDBOX_VOLUME'"
  fi
fi

# Auto-unwrap the default kit-set (`mcavage/hermes-signal:latest`) when
# composing --mixin kits so `sbx --cloud run` satisfies Docker Cloud's
# uploaded-kit validation (kind: workload + docker/inference + user mixins).
DEFAULT_WORKLOAD_KIT="mcavage/hermes-signal-workload:latest"
DEFAULT_INFERENCE_MIXIN="docker.io/docker/inference:0.1.8"
EFFECTIVE_KIT="$SANDBOX_KIT"
EFFECTIVE_MIXINS=()
if [ "${#MIXINS[@]}" -gt 0 ]; then
  case "$SANDBOX_KIT" in
    mcavage/hermes-signal|mcavage/hermes-signal:latest|docker.io/mcavage/hermes-signal|docker.io/mcavage/hermes-signal:latest)
      EFFECTIVE_KIT="$DEFAULT_WORKLOAD_KIT"
      EFFECTIVE_MIXINS+=("$DEFAULT_INFERENCE_MIXIN")
      ;;
  esac
  EFFECTIVE_MIXINS+=("${MIXINS[@]}")
fi

run_args=(--cloud run --detach --type "$SANDBOX_TYPE" --ttl "$SANDBOX_TTL" --name "$SANDBOX_NAME")
[ -n "$SANDBOX_VOLUME" ] && [ "$SANDBOX_VOLUME" != "none" ] && run_args+=(-v "${SANDBOX_VOLUME}:/var/lib/hermes-signal")
if [ "${#KIT_ARGS[@]}" -gt 0 ]; then
  for kv in "${KIT_ARGS[@]}"; do
    run_args+=(--kit-arg "$kv")
  done
fi
if [ "${#ALLOW_NETWORK[@]}" -gt 0 ]; then
  for host in "${ALLOW_NETWORK[@]}"; do
    run_args+=(--allow-network "$host")
  done
fi
if [ "${#STATIC_MCP[@]}" -gt 0 ]; then
  for srv in "${STATIC_MCP[@]}"; do
    run_args+=(--static-mcp "$srv")
  done
fi
if [ "${#EFFECTIVE_MIXINS[@]}" -gt 0 ]; then
  for mx in "${EFFECTIVE_MIXINS[@]}"; do
    run_args+=(--kit "$mx")
  done
fi
run_args+=("$EFFECTIVE_KIT")

if [ "$DRY_RUN" = 1 ]; then
  printf '  sbx'
  printf ' %q' "${run_args[@]}"
  echo
elif sbx --cloud inspect "$SANDBOX_NAME" >/dev/null 2>&1; then
  ok "sandbox '$SANDBOX_NAME' already exists; resuming verification"
  note "To recreate from scratch: sbx --cloud exec $SANDBOX_NAME hermes-signal save && sbx --cloud stop $SANDBOX_NAME && sbx --cloud rm --force $SANDBOX_NAME"
else
  t0=$SECONDS
  if ! sbx "${run_args[@]}" >/dev/null; then
    {
      echo
      echo "  Sandbox create failed. If the error above mentions:"
      if [ "$SANDBOX_TYPE" = included ]; then
        echo "    • included_grant_unavailable: this account (or your organization, if sbx uses one)"
        echo "      has no included sandbox. Re-run with --type micro (same size, but billed)."
      fi
      echo "    • sbx-login requires your Docker credential: run 'sbx login' again, then re-run this script."
    } >&2
    exit 1
  fi
  ok "sandbox '$SANDBOX_NAME' is up ($((SECONDS - t0))s)"
  note "In another terminal you can inspect anytime with: sbx --cloud exec -it $SANDBOX_NAME bash"
fi

# --- Step 3 & 4: Wait for DHI containers + verify doctor ---
SIGNAL_LINKED=0
if [ "$WAIT_READY" = 1 ]; then
  CUR=$((CUR + 1))
  step "$CUR" "$TOTAL" "Pulling & starting DHI containers (first boot takes ~2-3 min)"
  if [ "$DRY_RUN" = 1 ]; then
    echo "  sbx --cloud exec $SANDBOX_NAME /opt/hermes-signal/bin/hermes-containers ensure"
  else
    t0=$SECONDS
    sbx --cloud exec "$SANDBOX_NAME" /opt/hermes-signal/bin/hermes-containers ensure >/dev/null
    if [ "$BROWSER" != "false" ]; then
      ok "containers up: hs-hermes, hs-signal, hs-browser ($BROWSER) ($((SECONDS - t0))s)"
    else
      ok "containers up: hs-hermes, hs-signal ($((SECONDS - t0))s)"
    fi
  fi

  CUR=$((CUR + 1))
  step "$CUR" "$TOTAL" "Verifying lockdown & health (hermes-signal doctor)"
  if [ "$DRY_RUN" = 1 ]; then
    echo "  sbx --cloud exec $SANDBOX_NAME /opt/hermes-signal/bin/hermes-signal doctor"
  else
    doc_rc=0
    doc_out="$(sbx --cloud exec "$SANDBOX_NAME" /opt/hermes-signal/bin/hermes-signal doctor 2>&1)" || doc_rc=$?
    if [ -z "$doc_out" ] || ! grep -q '^Containers$' <<<"$doc_out"; then
      echo "  ! Doctor failed to run cleanly (exit $doc_rc):" >&2
      [ -n "$doc_out" ] && printf '%s\n' "$doc_out" | tail -n 15 | sed 's/^/    /' >&2
      die "health verification failed; inspect with: sbx --cloud exec $SANDBOX_NAME hermes-signal doctor"
    fi
    # Separate expected pre-link Signal/gateway items from real failures.
    if grep -q 'ok[[:space:]]*an account is linked' <<<"$doc_out"; then
      SIGNAL_LINKED=1
    fi
    if [ "$SIGNAL_LINKED" = 1 ]; then
      real_fails="$(printf '%s\n' "$doc_out" | grep -E '^[[:space:]]*FAIL[[:space:]]' || true)"
    else
      real_fails="$(printf '%s\n' "$doc_out" \
        | grep -E '^[[:space:]]*FAIL[[:space:]]' \
        | grep -vE 'an account is linked|allowlist configured|signal-cli API answers Hermes|gateway RUNNING|gateway process has HTTPS_PROXY' || true)"
    fi
    if [ -n "$real_fails" ]; then
      echo "  ! Some doctor checks failed:" >&2
      printf '%s\n' "$real_fails" | sed 's/^/    /' >&2
      die "sandbox failed health checks (run: sbx --cloud exec $SANDBOX_NAME hermes-signal doctor)"
    elif [ "$SIGNAL_LINKED" = 1 ]; then
      ok "all checks green (containers, lockdown, Hermes, and Signal linked)"
    else
      ok "all sandbox, lockdown, and Hermes checks green (Signal not linked yet)"
    fi
  fi
fi

# --- Step 5: Optional nightly root-VM rotator schedule ---
if [ "$WITH_ROTATOR" = 1 ]; then
  CUR=$((CUR + 1))
  step "$CUR" "$TOTAL" "Configuring nightly root-VM rotator (rotate-${SANDBOX_NAME} at ${ROTATE_TIME} ${UPDATE_TZ})"
  rot_args=(
    --name "$SANDBOX_NAME"
    --volume "$SANDBOX_VOLUME"
    --type "$SANDBOX_TYPE"
    --ttl "$SANDBOX_TTL"
    --kit "$SANDBOX_KIT"
    --time "$ROTATE_TIME"
    --timezone "$UPDATE_TZ"
  )
  if [ "${#KIT_ARGS[@]}" -gt 0 ]; then
    for kv in "${KIT_ARGS[@]}"; do
      rot_args+=(--kit-arg "$kv")
    done
  fi
  if [ "${#ALLOW_NETWORK[@]}" -gt 0 ]; then
    for host in "${ALLOW_NETWORK[@]}"; do
      rot_args+=(--allow-network "$host")
    done
  fi
  if [ "${#STATIC_MCP[@]}" -gt 0 ]; then
    for srv in "${STATIC_MCP[@]}"; do
      rot_args+=(--static-mcp "$srv")
    done
  fi
  if [ "${#MIXINS[@]}" -gt 0 ]; then
    for mx in "${MIXINS[@]}"; do
      rot_args+=(--mixin "$mx")
    done
  fi
  [ "$DRY_RUN" = 1 ] && rot_args+=(--dry-run)

  here="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" 2>/dev/null && pwd || true)"
  if [ -n "$here" ] && [ -x "$here/setup-rotator.sh" ]; then
    if [ "$DRY_RUN" = 1 ]; then
      DOCKER_USERNAME="${DOCKER_USERNAME:-}" DOCKER_PAT="${DOCKER_PAT:-}" "$here/setup-rotator.sh" "${rot_args[@]}" | sed 's/^/  /'
    else
      DOCKER_USERNAME="${DOCKER_USERNAME:-}" DOCKER_PAT="${DOCKER_PAT:-}" "$here/setup-rotator.sh" "${rot_args[@]}" >/dev/null
      ok "rotator schedule 'rotate-${SANDBOX_NAME}' ready (${ROTATE_TIME} ${UPDATE_TZ})"
    fi
  else
    if [ "$DRY_RUN" = 1 ]; then
      curl -fsSL https://raw.githubusercontent.com/mcavage/hermes-signal/main/scripts/setup-rotator.sh \
        | DOCKER_USERNAME="${DOCKER_USERNAME:-}" DOCKER_PAT="${DOCKER_PAT:-}" bash -s -- "${rot_args[@]}" | sed 's/^/  /'
    else
      curl -fsSL https://raw.githubusercontent.com/mcavage/hermes-signal/main/scripts/setup-rotator.sh \
        | DOCKER_USERNAME="${DOCKER_USERNAME:-}" DOCKER_PAT="${DOCKER_PAT:-}" bash -s -- "${rot_args[@]}" >/dev/null
      ok "rotator schedule 'rotate-${SANDBOX_NAME}' ready (${ROTATE_TIME} ${UPDATE_TZ})"
    fi
  fi
fi

echo
echo "Ready!"
if [ "$SIGNAL_LINKED" = 1 ]; then
  if [ "$SIGNAL_MODE" = "all" ]; then
    echo "  • Signal is linked (mode=all) — message the bot from an allowed number."
  else
    echo "  • Open Signal and text Note to Self — Hermes is already linked."
  fi
else
  echo "  • Link Signal:  sbx --cloud exec -it $SANDBOX_NAME hermes-signal link +15551234567"
fi
echo "  • Chat in TUI:  sbx --cloud attach $SANDBOX_NAME"
echo "  • Full status:  sbx --cloud exec $SANDBOX_NAME hermes-signal doctor"
if [ "$WITH_ROTATOR" != 1 ]; then
  echo "  • Enable nightly root-VM rotation later:"
  echo "    curl -fsSL https://raw.githubusercontent.com/mcavage/hermes-signal/main/scripts/setup-rotator.sh | bash"
fi
