#!/bin/bash
# Rotate a long-running hermes-signal cloud sandbox whenever its root sandbox
# kit (sbx/shell DHI base) or any composed mixin updates.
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
#   3. Preflights OCI manifest + blob fetch (including CDN redirects) for the
#      root kit AND every composed mixin BEFORE stopping or removing the live
#      sandbox, so a blocked egress host or missing tag aborts with zero downtime.
#   4. Requires `hermes-signal save` to succeed BEFORE stopping/removing when
#      exec is reachable (falling back to SIGTERM sync save on stop when cloud
#      sandbox-to-sandbox WebSocket exec returns 502).
#   5. 4-tier recreation + automatic rollback so a broken MCP server, broken
#      third-party mixin, or broken upstream kit NEVER leaves the sandbox dead:
#        Tier 1: full target (kit + mixins + static-mcp, 3x backoff retries)
#        Tier 2: drop --static-mcp
#        Tier 3: drop mixins (core hermes-signal kit only)
#        Tier 4: roll back to the previous working image/template digest
#      Tiers 2-4 bring the bot back online and still exit 1 to alert the operator.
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
#   SANDBOX_STATIC_MCP      Optional comma- or space-separated cloud MCP server names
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

# When composing mixins on top of the default kit-set (`mcavage/hermes-signal:latest`),
# Docker Cloud requires passing a `kind: workload` plus explicit `--kit` mixins.
DEFAULT_WORKLOAD_KIT="mcavage/hermes-signal-workload:latest"
DEFAULT_INFERENCE_MIXIN="docker.io/docker/inference:0.1.8"

# Pinned sbx release + verified SHA-256 checksums (auto-bumped by scripts/bump-deps.py).
SBX_VERSION="${SBX_VERSION:-v0.57.0}"
SBX_AMD64_SHA256="115ff8ba8d12d5fab74e82191ca21219acb34f203674c11f6eef71ed745c6089"
SBX_ARM64_SHA256="1de54a3b0beb65ab00305b995ac11255e50f9b761a23ee542f18e97319575e1c"

log() { printf '%s rotate: %s\n' "$(date -u +%FT%TZ)" "$*"; }
die() { echo "rotate: ERROR: $*" >&2; exit 1; }
# Distinct exit codes make headless `sbx --cloud schedule runs` failures
# immediately diagnosable (schedule runs report exit_code without stdout/stderr):
#   10 = sbx CLI download/verify   11 = sbx login          12 = volume safety guard
#   13 = sbx inspect               14 = OCI digest check   15 = OCI blob preflight
#   16 = hermes-signal save        17 = sbx stop/wait      18 = sbx rm
#   19 = sbx run (all 4 tiers)     20 = post-run verify    21 = rescued (degraded/rollback)
die_code() { local rc="$1"; shift; echo "rotate: ERROR [rc=$rc]: $*" >&2; exit "$rc"; }

ensure_sbx() {
  if command -v sbx >/dev/null 2>&1; then
    return 0
  fi
  local arch tarball url tmp bin expected actual
  case "$(uname -m)" in
    x86_64|amd64)  arch=amd64; expected="$SBX_AMD64_SHA256" ;;
    aarch64|arm64) arch=arm64; expected="$SBX_ARM64_SHA256" ;;
    *) die_code 10 "unsupported architecture: $(uname -m)" ;;
  esac
  tmp="$(mktemp -d /tmp/sbx-install.XXXXXX)"
  tarball="DockerSandboxes-linux-${arch}.tar.gz"
  url="https://github.com/docker/sbx-releases/releases/download/${SBX_VERSION}/${tarball}"
  log "downloading sbx CLI ${SBX_VERSION} (${arch}) from $url"
  curl -fsSL --retry 3 -o "$tmp/$tarball" "$url" || { rm -rf "$tmp"; die_code 10 "failed downloading $url"; }
  actual="$(sha256sum "$tmp/$tarball" | awk '{print $1}')"
  [ "$actual" = "$expected" ] || { rm -rf "$tmp"; die_code 10 "sbx tarball checksum mismatch (expected $expected, got $actual)"; }
  log "verified sbx CLI SHA-256 ($expected)"
  tar -xzf "$tmp/$tarball" -C "$tmp" || { rm -rf "$tmp"; die_code 10 "failed extracting $tarball"; }
  bin="$(find "$tmp" -type f -name sbx -perm -u+x | head -n 1)"
  [ -n "$bin" ] || { rm -rf "$tmp"; die_code 10 "sbx binary not found in release archive"; }
  mkdir -p /tmp/sbx-bin
  cp "$bin" /tmp/sbx-bin/sbx
  chmod 0755 /tmp/sbx-bin/sbx
  rm -rf "$tmp"
  export PATH="/tmp/sbx-bin:$PATH"
  log "installed $(sbx --version 2>&1 | head -n1)"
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

# Universal OCI Distribution Spec v2 inspector + preflight blob fetcher.
# Works with any public OCI registry (Docker Hub, ghcr.io, quay.io, gcr.io,
# *.pkg.dev, public.ecr.aws, etc.) and strips Authorization on cross-host CDN
# redirects (S3/R2/Cloudflare/CloudFront).
# Prints JSON: {"digest": "sha256:...", "created": "2026-..." or ""}
oci_inspect() {
  local mode="$1" ref="$2"
  python3 -I -B - "$mode" "$ref" <<'PY'
import email.utils
import json
import re
import sys
import urllib.error
import urllib.parse
import urllib.request

mode, raw_ref = sys.argv[1], sys.argv[2]
ref = raw_ref.removeprefix("oci://")

digest_pin = ""
if "@" in ref:
    ref, digest_pin = ref.split("@", 1)

parts = ref.split("/")
if len(parts) == 1:
    registry, repo = "registry-1.docker.io", f"library/{parts[0]}"
elif "." in parts[0] or ":" in parts[0] or parts[0] == "localhost":
    registry, repo = parts[0], "/".join(parts[1:])
else:
    registry, repo = "registry-1.docker.io", "/".join(parts)

if registry in ("docker.io", "index.docker.io", "registry.hub.docker.com"):
    registry = "registry-1.docker.io"
    if "/" not in repo:
        repo = f"library/{repo}"

tag = "latest"
if digest_pin:
    tag = digest_pin
elif ":" in repo.rsplit("/", 1)[-1]:
    repo, tag = repo.rsplit(":", 1)

ACCEPT = ", ".join([
    "application/vnd.oci.image.index.v1+json",
    "application/vnd.docker.distribution.manifest.list.v2+json",
    "application/vnd.oci.image.manifest.v1+json",
    "application/vnd.docker.distribution.manifest.v2+json",
])


class CrossHostAuthStripRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, req, fp, code, msg, headers, newurl):
        new_req = super().redirect_request(req, fp, code, msg, headers, newurl)
        if new_req is not None:
            old_host = urllib.parse.urlparse(req.full_url).netloc.lower()
            new_host = urllib.parse.urlparse(new_req.full_url).netloc.lower()
            if old_host != new_host:
                new_req.remove_header("Authorization")
                new_req.remove_header("authorization")
        return new_req


opener = urllib.request.build_opener(CrossHostAuthStripRedirect())


def fetch_token(www_auth: str) -> str:
    if not www_auth.lower().startswith("bearer "):
        return ""
    params = dict(re.findall(r'([a-zA-Z_]+)="([^"]*)"', www_auth))
    realm = params.pop("realm", "")
    if not realm:
        return ""
    sep = "&" if "?" in realm else "?"
    url = realm + (sep + urllib.parse.urlencode(params) if params else "")
    req = urllib.request.Request(url, headers={"User-Agent": "hermes-signal-rotator/1.0"})
    with opener.open(req, timeout=20) as r:
        data = json.loads(r.read().decode("utf-8"))
        return data.get("token") or data.get("access_token") or ""


def reg_open(url: str, *, method: str = "GET", accept: str | None = None, token: str = ""):
    hdrs = {"User-Agent": "hermes-signal-rotator/1.0"}
    if accept:
        hdrs["Accept"] = accept
    if token:
        hdrs["Authorization"] = f"Bearer {token}"
    req = urllib.request.Request(url, headers=hdrs, method=method)
    try:
        return opener.open(req, timeout=30), token
    except urllib.error.HTTPError as e:
        if e.code == 401:
            www = e.headers.get("WWW-Authenticate", "")
            tok = fetch_token(www)
            if tok:
                hdrs["Authorization"] = f"Bearer {tok}"
                req2 = urllib.request.Request(url, headers=hdrs, method=method)
                return opener.open(req2, timeout=30), tok
        raise


man_url = f"https://{registry}/v2/{repo}/manifests/{tag}"
resp, tok = reg_open(man_url, method="GET", accept=ACCEPT)
with resp:
    top_digest = (resp.headers.get("Docker-Content-Digest") or "").strip()
    top_lastmod = (resp.headers.get("Last-Modified") or "").strip()
    man = json.loads(resp.read().decode("utf-8"))

if not top_digest and digest_pin.startswith("sha256:"):
    top_digest = digest_pin

created = ""
anns = man.get("annotations") or {}
if isinstance(anns, dict):
    created = (anns.get("org.opencontainers.image.created") or "").strip()

child_man = man
manifests = man.get("manifests") or []
if manifests:
    for m in manifests:
        plat = m.get("platform") or {}
        if plat.get("architecture") in ("unknown", ""):
            continue
        dig = m.get("digest") or ""
        if dig.startswith("sha256:"):
            c_resp, tok = reg_open(f"https://{registry}/v2/{repo}/manifests/{dig}", method="GET", accept=ACCEPT, token=tok)
            with c_resp:
                child_man = json.loads(c_resp.read().decode("utf-8"))
            if not created:
                c_anns = child_man.get("annotations") or {}
                if isinstance(c_anns, dict):
                    created = (c_anns.get("org.opencontainers.image.created") or "").strip()
            break

cfg_digest = ((child_man.get("config") or {}).get("digest") or "").strip()
blob_digest = cfg_digest
if not blob_digest.startswith("sha256:"):
    for layer in child_man.get("layers") or []:
        dig = (layer.get("digest") or "").strip()
        if dig.startswith("sha256:"):
            blob_digest = dig
            break

if mode == "preflight" or (not created and cfg_digest.startswith("sha256:")):
    if not blob_digest.startswith("sha256:"):
        raise SystemExit(f"no verifiable blob digest found for {raw_ref}")
    b_resp, tok = reg_open(f"https://{registry}/v2/{repo}/blobs/{blob_digest}", method="GET", token=tok)
    with b_resp:
        body = b_resp.read(256 * 1024)
    if not created and blob_digest == cfg_digest:
        try:
            cfg_json = json.loads(body.decode("utf-8"))
            created = (cfg_json.get("created") or "").strip()
        except Exception:
            pass

if not created and top_lastmod:
    try:
        dt = email.utils.parsedate_to_datetime(top_lastmod)
        created = dt.isoformat()
    except Exception:
        pass

print(json.dumps({"digest": top_digest, "created": created}))
PY
}

# Compare two ISO-8601 timestamps; prints 1 if ts_a > ts_b else 0.
iso_is_newer() {
  python3 -I -B - "$1" "$2" <<'PY'
from datetime import datetime, timezone
import sys

def parse(s: str):
    s = s.strip()
    if not s:
        return None
    if s.endswith("Z"):
        s = s[:-1] + "+00:00"
    dt = datetime.fromisoformat(s)
    if dt.tzinfo is None:
        dt = dt.replace(tzinfo=timezone.utc)
    return dt

a, b = parse(sys.argv[1]), parse(sys.argv[2])
print("1" if (a is not None and b is not None and a > b) else "0")
PY
}

ensure_sbx

if [ -n "${DOCKER_USERNAME:-}" ] && [ -n "${DOCKER_PAT:-}" ]; then
  printf '%s\n' "$DOCKER_PAT" | sbx login --username "$DOCKER_USERNAME" --password-stdin >/dev/null \
    || die_code 11 "sbx login failed for ${DOCKER_USERNAME}"
fi

if [ "$SANDBOX_VOLUME" = "none" ] || [ -z "$SANDBOX_VOLUME" ]; then
  if [ "$ALLOW_EPHEMERAL_ROTATE" != "1" ]; then
    die_code 12 "refusing to rotate '$SANDBOX_NAME' without a persistent volume (SANDBOX_VOLUME=none would wipe state; set ALLOW_EPHEMERAL_ROTATE=1 to override)"
  fi
fi

# Resolve effective kit + mixin list.
# When composing mixins on top of the default kit-set (`mcavage/hermes-signal:latest`),
# unwrap to `mcavage/hermes-signal-workload:latest` + `docker/inference` + mixins so
# `sbx --cloud run` satisfies Docker Cloud's uploaded-kit validation.
USER_MIXINS=()
if [ -n "$SANDBOX_MIXINS" ]; then
  while IFS= read -r mx; do
    [ -n "$mx" ] && USER_MIXINS+=("$mx")
  done < <(split_list "$SANDBOX_MIXINS")
fi

EFFECTIVE_KIT="$SANDBOX_KIT"
EFFECTIVE_MIXINS=()
if [ "${#USER_MIXINS[@]}" -gt 0 ]; then
  case "$SANDBOX_KIT" in
    mcavage/hermes-signal|mcavage/hermes-signal:latest|docker.io/mcavage/hermes-signal|docker.io/mcavage/hermes-signal:latest)
      EFFECTIVE_KIT="$DEFAULT_WORKLOAD_KIT"
      EFFECTIVE_MIXINS+=("$DEFAULT_INFERENCE_MIXIN")
      ;;
  esac
  EFFECTIVE_MIXINS+=("${USER_MIXINS[@]}")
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
  die_code 13 "sbx --cloud inspect '$SANDBOX_NAME' failed: $inspect_err"
fi
rm -f "$inspect_err_f"

cur_img="$(printf '%s' "$inspect_json" | python3 -I -B -c 'import json, sys; print((json.load(sys.stdin).get("image") or "").strip())')"
cur_tmpl="$(printf '%s' "$inspect_json" | python3 -I -B -c 'import json, sys; print((json.load(sys.stdin).get("template") or "").strip())')"
cur_created="$(printf '%s' "$inspect_json" | python3 -I -B -c 'import json, sys; print((json.load(sys.stdin).get("created_at") or "").strip())')"
cur_d=""
[[ "$cur_img" == *@sha256:* ]] && cur_d="${cur_img#*@}"

# Determine whether rotation is needed:
#  - Plain registry kit-set (inspect has .image digest): exact digest check.
#  - Composed mixin template (inspect has .template + .created_at): check if
#    EFFECTIVE_KIT or any EFFECTIVE_MIXIN was built after sandbox created_at.
if [ "$FORCE_ROTATE" != "1" ]; then
  if [ -n "$cur_d" ] && [ "${#EFFECTIVE_MIXINS[@]}" -eq 0 ]; then
    meta="$(oci_inspect digest "$EFFECTIVE_KIT")" || die_code 14 "could not query latest digest for $EFFECTIVE_KIT"
    new_d="$(printf '%s' "$meta" | python3 -I -B -c 'import json, sys; print(json.load(sys.stdin).get("digest") or "")')"
    [ -n "$new_d" ] || die_code 14 "empty digest returned for $EFFECTIVE_KIT"
    if [ "$new_d" = "$cur_d" ]; then
      log "$SANDBOX_NAME is already on the latest kit image (${cur_d:0:19}); nothing to rotate."
      exit 0
    fi
    log "kit image moved forward: ${cur_d:0:19} -> ${new_d:0:19}"
  elif [ -n "$cur_created" ]; then
    need_rotate=0
    for ref in "$EFFECTIVE_KIT" ${EFFECTIVE_MIXINS[@]+"${EFFECTIVE_MIXINS[@]}"}; do
      meta="$(oci_inspect digest "$ref")" || die_code 14 "could not inspect OCI metadata for $ref"
      ref_created="$(printf '%s' "$meta" | python3 -I -B -c 'import json, sys; print(json.load(sys.stdin).get("created") or "")')"
      if [ -z "$ref_created" ]; then
        log "warning: OCI artifact '$ref' has no created timestamp; cannot auto-detect updates for it"
        continue
      fi
      if [ "$(iso_is_newer "$ref_created" "$cur_created")" = "1" ]; then
        log "kit/mixin '$ref' updated ($ref_created > sandbox $cur_created)"
        need_rotate=1
        break
      fi
    done
    if [ "$need_rotate" != "1" ]; then
      log "$SANDBOX_NAME (${cur_tmpl:-$cur_img}) is already up to date with all kits/mixins; nothing to rotate."
      exit 0
    fi
  else
    die_code 14 "could not determine running image digest or created_at from inspect JSON"
  fi
else
  log "FORCE_ROTATE=1 set; rotating $SANDBOX_NAME unconditionally"
fi

# 0. Preflight: verify this runner's egress proxy can pull manifest + blobs
#    (including CDN redirects) for EVERY target kit & mixin BEFORE stopping or
#    deleting the running sandbox.
for ref in "$EFFECTIVE_KIT" ${EFFECTIVE_MIXINS[@]+"${EFFECTIVE_MIXINS[@]}"}; do
  log "preflighting OCI manifest + blob fetch for $ref ..."
  oci_inspect preflight "$ref" >/dev/null \
    || die_code 15 "cannot fetch OCI blobs for '$ref' through egress proxy; aborting BEFORE stop/rm (re-run setup-rotator.sh so ALLOWED_HOSTS includes this registry's CDN)"
done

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
    if printf '%s' "$save_err" | grep -qiE 'Bad Gateway|API unreachable|Forbidden|403|websocket|dial|proxy'; then
      log "note: sandbox-to-sandbox WebSocket exec unavailable through cloud proxy; relying on hermes-autoupdate 30m + SIGTERM sync save on stop"
    else
      die_code 16 "hermes-signal save --strict failed inside '$SANDBOX_NAME' ($save_err); aborting rotation before stop/rm to protect state"
    fi
  else
    rm -f "$save_err_f"
  fi
else
  if ! sbx --cloud exec "$SANDBOX_NAME" /opt/hermes-signal/bin/hermes-signal save </dev/null 2>"$save_err_f"; then
    save_err="$(cat "$save_err_f" 2>/dev/null || true)"
    rm -f "$save_err_f"
    if printf '%s' "$save_err" | grep -qiE 'Bad Gateway|API unreachable|Forbidden|403|websocket|dial|proxy'; then
      log "note: ephemeral rotation and sandbox-to-sandbox WebSocket exec unavailable; proceeding"
    else
      die_code 16 "hermes-signal save failed inside '$SANDBOX_NAME': $save_err"
    fi
  else
    rm -f "$save_err_f"
  fi
fi

# 2. Stop cleanly and wait until stopped so the cloud volume snapshots cleanly.
log "stopping $SANDBOX_NAME ..."
sbx --cloud stop "$SANDBOX_NAME" </dev/null || die_code 17 "sbx --cloud stop '$SANDBOX_NAME' failed"
stopped=0
status=""
for _ in $(seq 1 60); do
  status="$(sbx --cloud inspect "$SANDBOX_NAME" --json </dev/null 2>/dev/null \
    | python3 -I -B -c 'import json, sys; d=json.load(sys.stdin); print((d.get("status") or d.get("state") or "").lower())' 2>/dev/null || true)"
  if [ "$status" = "stopped" ]; then
    stopped=1
    break
  fi
  sleep 3
done
[ "$stopped" = 1 ] || die_code 17 "$SANDBOX_NAME did not reach stopped state within 3 minutes (last status: ${status:-unknown}); aborting before rm to protect volume snapshot"

# 3. Remove the old sandbox.
log "removing stopped sandbox $SANDBOX_NAME ..."
sbx --cloud rm --force "$SANDBOX_NAME" </dev/null || die_code 18 "sbx --cloud rm '$SANDBOX_NAME' failed"

# 4. Recreate with 4-tier resilience + rollback so the sandbox is NEVER left dead.
build_run_args() {
  local mode="$1" # full | no-mcp | core-only | rollback
  local use_template=0
  if [ "$mode" = "rollback" ] && [ -z "$cur_img" ] && [ -n "$cur_tmpl" ]; then
    use_template=1
  fi
  run_args=(--cloud run --detach --ttl "$SANDBOX_TTL" --name "$SANDBOX_NAME")
  # `--template` only accepts `--type included` (paid shapes inherit sizing from template).
  if [ "$use_template" = "0" ] || [ "$SANDBOX_TYPE" = "included" ]; then
    run_args+=(--type "$SANDBOX_TYPE")
  fi
  [ -n "$SANDBOX_VOLUME" ] && [ "$SANDBOX_VOLUME" != "none" ] && run_args+=(-v "${SANDBOX_VOLUME}:/var/lib/hermes-signal")
  if [ -n "$SANDBOX_KIT_ARGS" ] && [ "$use_template" = "0" ]; then
    while IFS= read -r kv; do
      [ -n "$kv" ] && run_args+=(--kit-arg "$kv")
    done < <(split_list "$SANDBOX_KIT_ARGS")
  fi
  if [ -n "$SANDBOX_ALLOW_NETWORK" ]; then
    while IFS= read -r host; do
      [ -n "$host" ] && run_args+=(--allow-network "$host")
    done < <(split_list "$SANDBOX_ALLOW_NETWORK")
  fi
  if [ "$mode" = "full" ] && [ -n "$SANDBOX_STATIC_MCP" ]; then
    while IFS= read -r srv; do
      [ -n "$srv" ] && run_args+=(--static-mcp "$srv")
    done < <(split_list "$SANDBOX_STATIC_MCP")
  fi
  case "$mode" in
    full|no-mcp)
      if [ "${#EFFECTIVE_MIXINS[@]}" -gt 0 ]; then
        for mx in "${EFFECTIVE_MIXINS[@]}"; do
          run_args+=(--kit "$mx")
        done
      fi
      run_args+=("$EFFECTIVE_KIT")
      ;;
    core-only)
      run_args+=("$SANDBOX_KIT")
      ;;
    rollback)
      if [ -n "$cur_img" ]; then
        run_args+=("$cur_img")
      elif [ -n "$cur_tmpl" ]; then
        run_args+=(--template "$cur_tmpl")
      else
        return 1
      fi
      ;;
  esac
}

try_create() {
  local label="$1" attempts="$2"
  local attempt err_f
  for attempt in $(seq 1 "$attempts"); do
    log "creating fresh sandbox [$label] (attempt $attempt/$attempts): sbx ${run_args[*]}"
    err_f="$(mktemp /tmp/rot-run-err.XXXXXX)"
    if sbx "${run_args[@]}" </dev/null 2>"$err_f"; then
      rm -f "$err_f"
      return 0
    fi
    run_err="$(cat "$err_f" 2>/dev/null || true)"
    rm -f "$err_f"
    log "[$label] attempt $attempt/$attempts failed: $run_err"
    [ "$attempt" -lt "$attempts" ] && sleep $((attempt * 5))
  done
  return 1
}

created=0
degraded_reason=""
run_err=""

# Tier 1: full target config (3 retries with backoff for Included-slot / volume-detach settle).
build_run_args full
if try_create "full" 3; then
  created=1
fi

# Tier 2: drop --static-mcp if MCP gateway provisioning broke.
if [ "$created" != "1" ] && [ -n "$SANDBOX_STATIC_MCP" ]; then
  log "WARNING: retrying '$SANDBOX_NAME' without --static-mcp ($SANDBOX_STATIC_MCP)"
  build_run_args no-mcp
  if try_create "no-mcp" 2; then
    created=1
    degraded_reason="dropped --static-mcp ($SANDBOX_STATIC_MCP)"
  fi
fi

# Tier 3: drop mixins and boot core kit alone so a broken third-party mixin cannot kill the bot.
if [ "$created" != "1" ] && [ "${#EFFECTIVE_MIXINS[@]}" -gt 0 ]; then
  log "WARNING: retrying '$SANDBOX_NAME' with core kit only ($SANDBOX_KIT)"
  build_run_args core-only
  if try_create "core-only" 2; then
    created=1
    degraded_reason="dropped mixins (${USER_MIXINS[*]})"
  fi
fi

# Tier 4: roll back to the previously running immutable image/template so the bot stays alive.
if [ "$created" != "1" ] && build_run_args rollback; then
  log "WARNING: rolling back '$SANDBOX_NAME' to previous known-good ${cur_img:-$cur_tmpl}"
  if try_create "rollback" 2; then
    created=1
    degraded_reason="rolled back to previous ${cur_img:-$cur_tmpl}"
  fi
fi

[ "$created" = "1" ] || die_code 19 "could not recreate or roll back sandbox '$SANDBOX_NAME': $run_err"

# 5. Verify the recreated sandbox is running via plain-HTTPS `sbx --cloud inspect --json`.
new_state=""
new_ref=""
for _ in $(seq 1 20); do
  new_json="$(sbx --cloud inspect "$SANDBOX_NAME" --json </dev/null 2>/dev/null || true)"
  if [ -n "$new_json" ]; then
    new_state="$(printf '%s' "$new_json" | python3 -I -B -c 'import json, sys; d=json.load(sys.stdin); print((d.get("status") or d.get("state") or "").lower())' 2>/dev/null || true)"
    new_ref="$(printf '%s' "$new_json" | python3 -I -B -c 'import json, sys; d=json.load(sys.stdin); print((d.get("image") or d.get("template") or "").strip())' 2>/dev/null || true)"
    [ "$new_state" = "running" ] && [ -n "$new_ref" ] && break
  fi
  sleep 3
done
[ "$new_state" = "running" ] || die_code 20 "recreated sandbox '$SANDBOX_NAME' is not running (state: ${new_state:-unknown})"
[ -n "$new_ref" ] || die_code 20 "could not verify image/template on recreated sandbox '$SANDBOX_NAME'"

if [ -n "$degraded_reason" ]; then
  log "WARNING: $SANDBOX_NAME is UP ($new_ref) in degraded mode: $degraded_reason"
  exit 21
fi
if [ "$FORCE_ROTATE" != "1" ] && [ -n "${cur_d:-}" ] && [ "${#EFFECTIVE_MIXINS[@]}" -eq 0 ] && [[ "$new_ref" == *"$cur_d" ]]; then
  die_code 20 "recreated sandbox '$SANDBOX_NAME' still reports old kit digest ($new_ref)"
fi
log "rotation complete: $SANDBOX_NAME is up ($new_ref)"
