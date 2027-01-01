#!/bin/bash
# Smoke-test a build of the four images the way the kit uses them (no Docker-in-Docker):
#   workload  thin sbx/shell admin plane: sub-second bootstrap, YAML Python for docker/inference, scripts
#   hermes    DHI Python 3.14 + immutable Hermes: answers telemetry, supervises the gateway
#   signal    DHI Java 25 + signal-cli: loads libsignal, reaches Signal, parks until linked
#   browser   DHI Debian 13 + native Chromium: self-contained, sandboxed headless launch
#
#   scripts/smoke.sh <workload> <hermes> <signal> <browser> [expected-hermes-release]
# Used by CI (.github/workflows/publish.yml); also runs locally on a built set.
set -euo pipefail

workload="${1:?usage: smoke.sh <workload> <hermes> <signal> <browser> [expected-hermes-release] [lightpanda] [wrangler] [gog]}"
hermes="${2:?}"; signal="${3:?}"; browser="${4:?}"; expect="${5:-}"; lightpanda="${6:-}"; wrangler="${7:-}"; gog="${8:-}"
here="$(cd "$(dirname "$0")" && pwd)"
tmp="$(mktemp -d)"
SMOKE_ID="$$"
SMOKE_CTR="smoke-hermes-${SMOKE_ID}"
SMOKE_VOLS=("hs-smoke-cache-${SMOKE_ID}" "hs-smoke-local-${SMOKE_ID}" "hs-smoke-config-${SMOKE_ID}")
# Files the containers created are owned by uid 1000, not the CI user: remove them as root in a container.
cleanup() {
  docker rm -f "$SMOKE_CTR" >/dev/null 2>&1 || true
  docker volume rm -f "${SMOKE_VOLS[@]}" >/dev/null 2>&1 || true
  docker run --rm -u root -v "$tmp:/t" --entrypoint sh "$workload" -c 'rm -rf /t/home' >/dev/null 2>&1 || true
  rm -rf "$tmp" 2>/dev/null || true
}
trap cleanup EXIT

need() {
  local msg="$1"; shift
  if "$@"; then printf 'ok    %s\n' "$msg"; else printf 'FAIL  %s\n' "$msg" >&2; exit 1; fi
}
RO=(--read-only --tmpfs /tmp:rw,exec,nosuid,size=512m --cap-drop ALL --security-opt no-new-privileges)
# Match production low_mem create_signal() limits (384m RAM, 128m /tmp) so an
# unstripped libsignal_jni.so overflowing /tmp fails CI before publish.
RO_SIG=(--read-only --memory 384m --tmpfs /tmp:rw,exec,nosuid,size=128m --cap-drop ALL --security-opt no-new-privileges)

echo "== signal image ($(docker run --rm --entrypoint java "$signal" -version 2>&1 | sed -n '1p'))"
out="$(docker run --rm "${RO_SIG[@]}" --tmpfs /data/signal-cli:rw,uid=1001,gid=1001,mode=0700 --entrypoint timeout "$signal" 45 /opt/hermes-signal/bin/signal-cli-run link -n ci-smoke 2>&1 || true)"
need "signal-cli link printed a device-link URI (libsignal loads in 128m /tmp, Signal is reachable)" grep -q '^sgnl://linkdevice' <<<"$out"
out="$(docker run --rm "${RO_SIG[@]}" --tmpfs /data/signal-cli:rw,uid=1001,gid=1001,mode=0700 --entrypoint timeout "$signal" 8 /opt/hermes-signal/bin/signal-container-entry 2>&1 || true)"
need "signal entrypoint parks until an account is linked" grep -q 'no account linked yet' <<<"$out"
out="$(docker run --rm "${RO_SIG[@]}" --tmpfs /data/signal-cli:rw,uid=1001,gid=1001,mode=0700 --entrypoint bash "$signal" -c 'mkdir -p /data/signal-cli/data; echo "{\"accounts\":[{\"path\":\"x\",\"number\":\"+15551234567\"}]}" > /data/signal-cli/data/accounts.json; signal-container-account')"
need "signal account lookup parses accounts.json" test "$out" = "+15551234567"
need "signal-proxy enforces note-to-self and blocks local-file attachments" docker run --rm --entrypoint python3 "$signal" -I -c '
import importlib.machinery, importlib.util
loader = importlib.machinery.SourceFileLoader("sp", "/opt/hermes-signal/bin/signal-proxy")
spec = importlib.util.spec_from_loader("sp", loader)
sp = importlib.util.module_from_spec(spec); loader.exec_module(sp)
req, _, _ = sp.build_safe_rpc({"jsonrpc":"2.0","id":1,"method":"send","params":{"recipient":["+15551234567"],"message":"hi"}}, "+15551234567", "uuid-1", "note-to-self")
assert req and req["params"] == {"account":"+15551234567","recipient":["+15551234567"],"message":"hi"}, req
bad1, _, _ = sp.build_safe_rpc({"jsonrpc":"2.0","id":2,"method":"send","params":{"recipient":["+15551234567"],"attachments":["/data/signal-cli/data/accounts.json"]}}, "+15551234567", "uuid-1", "note-to-self")
assert bad1 is None
bad2, _, _ = sp.build_safe_rpc({"jsonrpc":"2.0","id":3,"method":"send","params":{"recipient":["+15559999999"],"message":"leak"}}, "+15551234567", "uuid-1", "note-to-self")
assert bad2 is None
bad3, _, _ = sp.build_safe_rpc({"jsonrpc":"2.0","id":4,"method":"send","params":{"username":"alice.01","message":"leak"}}, "+15551234567", "uuid-1", "note-to-self")
assert bad3 is None
'

echo "== workload image: thin admin plane (no 3 GB seed)"
out="$(docker run --rm --entrypoint bash "$workload" -c '
  set -euo pipefail
  hermes-bootstrap 2>&1
  /opt/hermes-agent/app/.venv/bin/python -c "import yaml; print(\"yaml ok\")"
')"; echo "$out"
need "bootstrap prepared ~/.hermes cleanly" grep -q '^Hermes state directory ready:' <<<"$out"
need "hermes-python provides YAML for docker/inference" grep -q '^yaml ok$' <<<"$out"
need "no 3 GB seed left in workload image" docker run --rm --entrypoint bash "$workload" -c 'test ! -e /opt/hermes-seed'
need "admin scripts are present and valid" docker run --rm --entrypoint bash "$workload" -c 'for f in hermes-containers hermes-services hermes-signal hermes-autoupdate hermes-bootstrap; do bash -n /opt/hermes-signal/bin/$f; done && python3 -c "import ast; ast.parse(open(\"/opt/hermes-signal/bin/hs-cli-shim\").read())"'
need "autoupdate computes next 00:30 PT window" docker run --rm --entrypoint bash "$workload" -c 'out="$(/opt/hermes-signal/bin/hermes-autoupdate --next)"; echo "$out"; grep -Eq "^[0-9]+ [0-9]{4}-[0-9]{2}-[0-9]{2} 00:30:00 P[SD]T$" <<<"$out"'

echo "== hermes container: DHI Python 3.14 + immutable Hermes"
mkdir -p "$tmp/home"
docker run --rm -u root -v "$tmp/home:/home/agent/.hermes" --entrypoint sh "$workload" -c 'chown 1000:1000 /home/agent/.hermes && chmod 0700 /home/agent/.hermes'
docker run -d --name "$SMOKE_CTR" "${RO[@]}" -v "$tmp/home:/home/agent/.hermes" \
  -v "${SMOKE_VOLS[0]}:/home/agent/.cache" -v "${SMOKE_VOLS[1]}:/home/agent/.local" -v "${SMOKE_VOLS[2]}:/home/agent/.config" \
  -e TZ=America/Los_Angeles -e HERMES_KIT_AUTOUPDATE=true "$hermes" >/dev/null
status=""
for _ in $(seq 1 30); do
  status="$(docker exec "$SMOKE_CTR" supervisorctl -c /etc/hermes-signal/supervisord-hermes.conf status 2>/dev/null || true)"
  grep -Eq '^hermes-gateway +(RUNNING|STARTING|EXITED)' <<<"$status" && break; sleep 2
done
echo "$status"
version_full="$(docker exec "$SMOKE_CTR" hermes --version 2>&1)"
version="$(printf '%s\n' "$version_full" | sed -n '1p')"; echo "installed: $version"
if [ -n "$expect" ] && ! grep -qF "${expect#v}" <<<"$version"; then
  echo "::warning::latest release is $expect but the packaged Hermes reports: $version"
fi
need "hermes-gateway supervised (not BACKOFF/FATAL)" grep -Eq '^hermes-gateway +(RUNNING|STARTING|EXITED)' <<<"$status"
need "no pm install-out-of-sync warning on startup" bash -c "! grep -q 'install out of sync' <<<\"\$1\"" _ "$version_full"
need "pm-pinned tools work (rg, node, npm, pnpm, ffmpeg)" docker exec "$SMOKE_CTR" sh -c 'rg --version >/dev/null && node --version >/dev/null && npm --version >/dev/null && pnpm --version >/dev/null && ffmpeg -version >/dev/null'
need "timezone defaulted from TZ in config.yaml" docker exec "$SMOKE_CTR" grep -q '^timezone: America/Los_Angeles' /home/agent/.hermes/config.yaml
need "telemetry question answered (off)" docker exec "$SMOKE_CTR" grep -q '^telemetry:' /home/agent/.hermes/config.yaml
need "hermes pm runtime resolves (pm status)" docker exec "$SMOKE_CTR" hermes pm status
need "hermes_bootstrap keeps mcp SDK, baseline [all] selection, and zero pm drift" docker exec "$SMOKE_CTR" \
  /opt/hermes-agent/.venv/bin/python -c 'import hermes_bootstrap, mcp; from pm import install; assert install.venv_is_current(extras=["web", "mcp"]); d = install.drift(); assert not d, d'
need "hermes links patched SQLite >= 3.51.3 (WAL-safe)" docker exec "$SMOKE_CTR" \
  /opt/hermes-agent/.venv/bin/python -I -c 'import sqlite3; assert sqlite3.sqlite_version_info >= (3, 51, 3), sqlite3.sqlite_version'
need "gateway run --external-supervisor exists" grep -q -- '--external-supervisor' <<<"$(docker exec "$SMOKE_CTR" hermes gateway run --help 2>&1)"
need "chat --oneshot exists" grep -q -- '--oneshot' <<<"$(docker exec "$SMOKE_CTR" hermes chat --help 2>&1)"
need "acp subcommand exists" docker exec "$SMOKE_CTR" hermes acp --help >/dev/null 2>&1
need "agent has no root, sudo or docker" bash -c "[ \"\$(docker exec \"$SMOKE_CTR\" id -u)\" = 1000 ] && ! docker exec \"$SMOKE_CTR\" sh -c 'command -v sudo docker' >/dev/null 2>&1"
docker rm -f "$SMOKE_CTR" >/dev/null; docker volume rm -f "${SMOKE_VOLS[@]}" >/dev/null 2>&1 || true

echo "== browser image: self-contained Chromium Headless Shell on DHI Debian 13"
BR=(docker run --rm "${RO[@]}" --entrypoint bash "$browser" -c)
need "Chromium Headless Shell binary present" "${BR[@]}" 'test -x /usr/lib/chromium/chromium-headless-shell'
need "chromium-headless-shell --version runs" "${BR[@]}" '/usr/lib/chromium/chromium-headless-shell --version'
need "certutil (NSS proxy CA trust) present" "${BR[@]}" 'command -v certutil >/dev/null'
need "cdp-forward is valid Python" "${BR[@]}" "python3 -c \"import ast; ast.parse(open('/opt/hermes-signal/bin/cdp-forward').read())\""
need "browser entrypoint syntax is valid" "${BR[@]}" "bash -n /opt/hermes-signal/bin/browser-container-entry"
# Chromium with its own sandbox on needs the user namespaces the seccomp profile allows; some CI hosts
# (AppArmor-restricted userns) refuse them, so this is reported, not enforced (the sandbox check does it).
if docker run --rm --cap-drop ALL --security-opt no-new-privileges --security-opt "seccomp=$here/../base/etc/seccomp-chromium.json" \
     --read-only --tmpfs /tmp:rw,exec,nosuid,size=512m --shm-size 512m --entrypoint bash "$browser" \
     -c "/usr/lib/chromium/chromium-headless-shell --disable-gpu --user-data-dir=/tmp/p --dump-dom about:blank 2>&1 | grep -q '<html'"; then
  echo "ok    Chromium Headless Shell runs with its own sandbox on"
else
  echo "::warning::Chromium Headless Shell did not run with its sandbox on on this host (check on a real sandbox: hermes-containers check)"
fi

if [ -n "$lightpanda" ]; then
  echo "== lightpanda image: self-contained Lightpanda on DHI Debian 13"
  LP=(docker run --rm "${RO[@]}" --entrypoint bash "$lightpanda" -c)
  need "Lightpanda binary present" "${LP[@]}" 'test -x /usr/local/bin/lightpanda'
  need "lightpanda version runs" "${LP[@]}" 'LIGHTPANDA_DISABLE_TELEMETRY=true /usr/local/bin/lightpanda version'
  need "lightpanda entrypoint syntax is valid" "${LP[@]}" 'bash -n /opt/hermes-signal/bin/lightpanda-container-entry'
  need "lightpanda serves CDP /json/version in read-only container" "${LP[@]}" '
    LIGHTPANDA_DISABLE_TELEMETRY=true /usr/local/bin/lightpanda serve --host 127.0.0.1 --port 9222 --disable-metrics >/tmp/lp.log 2>&1 &
    pid=$!; trap "kill $pid 2>/dev/null || true" EXIT
    for _ in 1 2 3 4 5 6 7 8 9 10; do
      if python3 -I -c "import urllib.request; b=urllib.request.urlopen(\"http://127.0.0.1:9222/json/version\", timeout=2).read(); assert b\"webSocketDebuggerUrl\" in b" 2>/dev/null; then
        exit 0
      fi
      sleep 0.5
    done
    cat /tmp/lp.log >&2 || true
    exit 1
  '
fi

if [ -n "$wrangler" ]; then
  echo "== wrangler sidecar image: isolated read-only Wrangler on DHI Node 24"
  WR=(docker run --rm "${RO[@]}" -u 1003:1003 --entrypoint bash "$wrangler" -c)
  need "wrangler binary present" "${WR[@]}" 'test -x /usr/local/bin/wrangler'
  need "wrangler runs as non-root uid 1003" "${WR[@]}" '[ "$(id -u)" = 1003 ]'
  need "wrangler --version runs in read-only container" "${WR[@]}" 'HOME=/tmp XDG_CONFIG_HOME=/tmp WRANGLER_SEND_METRICS=false /usr/local/bin/wrangler --version'
  need "wrangler bridge enforces auth + read-only policy" docker run --rm "${RO[@]}" -u 1003:1003 \
    -e HS_BRIDGE_TOKEN=smoke-tok -e HS_ALLOWED_CLIENT_IP=127.0.0.1 \
    --entrypoint bash "$wrangler" -c '
      python3 -I /opt/cli-bridge/server.py >/tmp/br.log 2>&1 &
      pid=$!; trap "kill $pid 2>/dev/null || true" EXIT
      python3 -I - << "PY"
import json, time, urllib.error, urllib.request
for _ in range(30):
    try:
        if urllib.request.urlopen("http://127.0.0.1:8080/healthz", timeout=2).status == 200:
            break
    except Exception:
        time.sleep(0.2)
else:
    raise SystemExit("bridge /healthz never came up")

def call(argv, tok=None):
    hdr = {"Content-Type": "application/json"}
    if tok:
        hdr["Authorization"] = f"Bearer {tok}"
    req = urllib.request.Request("http://127.0.0.1:8080/exec", data=json.dumps({"argv": argv}).encode(), headers=hdr, method="POST")
    try:
        with urllib.request.urlopen(req, timeout=5) as r:
            return r.status
    except urllib.error.HTTPError as e:
        return e.code

assert call(["whoami"]) == 401, "expected 401 without token"
for bad in (
    ["deploy"],
    ["login"],
    ["deployments", "delete"],
    ["deployments", "list", "--config", "/tmp/x"],
    ["d1", "execute", "db", "--local", "--command", "SELECT 1"],
    ["d1", "execute", "db", "--remote", "--file", "/data/.token"],
    ["d1", "execute", "db", "--remote", "--command", "DROP TABLE users"],
    ["d1", "execute", "db", "--remote", "--command", "SELECT 1; DELETE FROM users"],
):
    code = call(bad, tok="smoke-tok")
    assert code == 403, f"expected 403 for {bad}, got {code}"
PY
    '
fi

if [ -n "$gog" ]; then
  echo "== gog sidecar image: isolated read-only + agent-owned-docs gog on DHI Debian 13"
  GG=(docker run --rm "${RO[@]}" -u 1002:1002 --tmpfs /data:rw,uid=1002,gid=1002,mode=0700 --entrypoint bash "$gog" -c)
  need "gog binary present" "${GG[@]}" 'test -x /usr/local/bin/gog'
  need "gog runs as non-root uid 1002" "${GG[@]}" '[ "$(id -u)" = 1002 ]'
  need "gog --version runs in read-only container" "${GG[@]}" '/usr/local/bin/gog --version'
  need "gog bridge enforces auth + read-only + owned-doc + no-sharing policy" docker run --rm "${RO[@]}" -u 1002:1002 \
    --tmpfs /data:rw,uid=1002,gid=1002,mode=0700 \
    -e HS_BRIDGE_TOKEN=smoke-tok -e HS_ALLOWED_CLIENT_IP=127.0.0.1 \
    --entrypoint bash "$gog" -c '
      python3 -I /opt/cli-bridge/server.py >/tmp/br.log 2>&1 &
      pid=$!; trap "kill $pid 2>/dev/null || true" EXIT
      python3 -I - << "PY"
import json, time, urllib.error, urllib.request
for _ in range(30):
    try:
        if urllib.request.urlopen("http://127.0.0.1:8080/healthz", timeout=2).status == 200:
            break
    except Exception:
        time.sleep(0.2)
else:
    raise SystemExit("gog bridge /healthz never came up")

def call(argv, tok=None):
    hdr = {"Content-Type": "application/json"}
    if tok:
        hdr["Authorization"] = f"Bearer {tok}"
    req = urllib.request.Request("http://127.0.0.1:8080/exec", data=json.dumps({"argv": argv}).encode(), headers=hdr, method="POST")
    try:
        with urllib.request.urlopen(req, timeout=5) as r:
            return r.status
    except urllib.error.HTTPError as e:
        return e.code

assert call(["gmail", "search", "in:inbox"]) == 401, "expected 401 without token"
for bad in (
    ["auth", "list"],
    ["gmail", "send", "--to", "a@b.com"],
    ["gmail", "drafts", "create"],
    ["calendar", "create", "--summary", "x"],
    ["drive", "share", "1234567890abcd"],
    ["drive", "delete", "1234567890abcd"],
    ["docs", "create", "Shared", "--parent", "folder123456"],
    ["docs", "write", "unownedDocId12345", "--text", "pwn"],
    ["docs", "write", "unownedDocId12345", "--file", "/data/.keyring-password"],
    ["docs", "insert-image", "unownedDocId12345"],
):
    code = call(bad, tok="smoke-tok")
    assert code == 403, f"expected 403 for {bad}, got {code}"
PY
    '
fi
echo "smoke test passed"
