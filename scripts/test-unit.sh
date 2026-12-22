#!/usr/bin/env bash
# Fast unit & security contract test suite (no Docker required; runs in CI and locally).
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

pass() { printf '  ok    %s\n' "$1"; }
fail() { printf '  FAIL  %s\n' "$1" >&2; exit 1; }
assert_fails() {
  local label="$1"; shift
  if "$@" >/dev/null 2>&1; then
    fail "expected failure but succeeded: $label"
  fi
}

echo "== 1. Syntax & static security checks =="
for f in \
  base/bin/hermes \
  base/bin/hermes-autoupdate \
  base/bin/hermes-bootstrap \
  base/bin/hermes-container-entry \
  base/bin/hermes-containers \
  base/bin/hermes-gateway-run \
  base/bin/hermes-services \
  base/bin/hermes-signal \
  base/bin/hermes-signal-lib \
  base/bin/hermes-skills-sync \
  base/bin/browser-container-entry \
  base/bin/lightpanda-container-entry \
  base/bin/signal-cli-run \
  base/bin/signal-container-account \
  base/bin/signal-container-entry \
  scripts/setup-cloud.sh \
  scripts/setup-rotator.sh \
  scripts/rotate-cloud-sandbox.sh \
  scripts/smoke.sh \
  examples/sidecars/gog/entrypoint.sh; do
  bash -n "$f" || fail "bash -n $f"
done
pass "all shell scripts pass bash -n"

for f in \
  base/bin/cdp-forward \
  base/bin/hs-cli-shim \
  base/bin/signal-proxy \
  examples/sidecars/cli-bridge/cli-bridge-server.py \
  scripts/bump-deps.py \
  scripts/hub-describe.py; do
  python3 -I -B -c "import ast, sys; ast.parse(open(sys.argv[1]).read())" "$f" || fail "python AST $f"
done
pass "all Python scripts parse cleanly"

python3 -I -B -c "import json; json.load(open('base/etc/seccomp-chromium.json'))" || fail "seccomp JSON"
pass "seccomp-chromium.json is valid JSON"

if grep -En '(^|[[:space:];|&])eval[[:space:]]' base/bin/hermes-signal scripts/rotate-cloud-sandbox.sh; then
  fail "forbidden eval found in admin-plane script"
fi
if grep -En 'python3[[:space:]]+-c' base/bin/hermes-autoupdate base/bin/hermes-containers base/bin/hermes-signal base/bin/hermes-signal-lib base/bin/hermes-bootstrap scripts/rotate-cloud-sandbox.sh; then
  fail "unisolated python3 -c found in admin-plane script (use python3 -I)"
fi
pass "admin-plane scripts have zero eval and use isolated python3 -I"

echo "== 2. signal-proxy security contract =="
python3 -I -B - <<'PY'
import importlib.machinery, importlib.util, json, os, socket, subprocess, sys, tempfile, time, urllib.error, urllib.request

loader = importlib.machinery.SourceFileLoader("signal_proxy", "base/bin/signal-proxy")
spec = importlib.util.spec_from_loader("signal_proxy", loader)
sp = importlib.util.module_from_spec(spec)
loader.exec_module(sp)

SELF_NUM = "+15551234567"
SELF_UUID = "11111111-2222-3333-4444-555555555555"

# 1. Valid self send rebuilds typed params & drops unknown fields
req, fc, err = sp.build_safe_rpc({
    "jsonrpc": "2.0", "id": 1, "method": "send",
    "params": {"recipient": [SELF_NUM], "message": "hello", "sneakyExtra": "dropme"},
}, SELF_NUM, SELF_UUID, "note-to-self")
assert req is not None and not fc and not err, (req, fc, err)
assert req["params"] == {"account": SELF_NUM, "recipient": [SELF_NUM], "message": "hello"}, req

# 2. Local-file parameters blocked in BOTH modes (send attachments, previewImage, avatar)
for mode in ("note-to-self", "all"):
    for method, key in (("send", "attachments"), ("send", "previewImage"), ("updateProfile", "avatar")):
        bad, _, _ = sp.build_safe_rpc({
            "jsonrpc": "2.0", "id": 2, "method": method,
            "params": {"recipient": [SELF_NUM], key: ["/data/signal-cli/data/accounts.json"]},
        }, SELF_NUM, SELF_UUID, mode)
        assert bad is None, (mode, method, key, bad)

# 3. Admin methods blocked even in `all` mode
for admin_m in ("link", "unregister", "deleteLocalAccountData", "setPin"):
    bad, _, _ = sp.build_safe_rpc({"jsonrpc": "2.0", "id": 2, "method": admin_m, "params": {}}, SELF_NUM, SELF_UUID, "all")
    assert bad is None, admin_m

# 4. Off-thread recipient / username / groupId / account spoofing blocked in note-to-self
for params in (
    {"recipient": ["+15559999999"], "message": "x"},
    {"username": "victim.01", "message": "x"},
    {"groupId": "abc==", "message": "x"},
    {"recipient": [SELF_NUM], "account": "+15559999999", "message": "x"},
    {"recipient": [SELF_NUM], "quoteAuthor": "+15559999999", "message": "x"},
):
    bad, _, _ = sp.build_safe_rpc({"jsonrpc": "2.0", "id": 3, "method": "send", "params": params}, SELF_NUM, SELF_UUID, "note-to-self")
    assert bad is None, params

# 5. listContacts fails closed on unexpected shape and filters other contacts
filtered = sp.filter_contacts_response({
    "jsonrpc": "2.0", "id": 4,
    "result": [{"number": SELF_NUM}, {"number": "+15559999999"}],
}, SELF_NUM, SELF_UUID)
assert len(filtered["result"]) == 1 and filtered["result"][0]["number"] == SELF_NUM
closed = sp.filter_contacts_response({"jsonrpc": "2.0", "id": 5, "result": {"unexpected": "leak"}}, SELF_NUM, SELF_UUID)
assert closed["result"] == []

# 6. Attachment allowlist is scoped to active account
ev = {"envelope": {"syncMessage": {"sentMessage": {"destinationNumber": SELF_NUM, "attachments": [{"id": "att-1"}]}}}}
assert sp.is_note_to_self_event(ev, SELF_NUM, SELF_UUID)
ok_att, _, _ = sp.build_safe_rpc({"jsonrpc": "2.0", "id": 6, "method": "getAttachment", "params": {"id": "att-1"}}, SELF_NUM, SELF_UUID, "note-to-self")
assert ok_att is not None
bad_att, _, _ = sp.build_safe_rpc({"jsonrpc": "2.0", "id": 7, "method": "getAttachment", "params": {"id": "att-1"}}, "+15550000000", "other-uuid", "note-to-self")
assert bad_att is None

# 7. Live HTTP test: unknown routes return 404 (never pass through)
s = socket.socket(); s.bind(("127.0.0.1", 0)); port = s.getsockname()[1]; s.close()
with tempfile.TemporaryDirectory() as td:
    os.makedirs(os.path.join(td, "data"))
    open(os.path.join(td, "data", "accounts.json"), "w").write(json.dumps({"accounts": [{"number": SELF_NUM, "uuid": SELF_UUID}]}))
    env = os.environ.copy()
    env.update({"HS_SIGNAL_DATA": td, "HS_SIGNAL_MODE": "note-to-self"})
    p = subprocess.Popen([sys.executable, "-I", "-B", "base/bin/signal-proxy", "127.0.0.1", str(port), "127.0.0.1", "1"], env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    try:
        ready = False
        for _ in range(50):
            try:
                with socket.create_connection(("127.0.0.1", port), timeout=0.2):
                    ready = True
                    break
            except OSError:
                time.sleep(0.1)
        assert ready, "signal-proxy did not bind port"
        opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))
        for method, path in (("GET", "/api/v1/other"), ("POST", "/api/v1/other")):
            req_h = urllib.request.Request(f"http://127.0.0.1:{port}{path}", data=(b"{}" if method == "POST" else None), method=method)
            try:
                opener.open(req_h, timeout=5)
                raise AssertionError(f"{method} {path} should have returned 404")
            except urllib.error.HTTPError as exc:
                assert exc.code == 404, (method, path, exc.code)
    finally:
        p.terminate(); p.wait(timeout=5)
PY
pass "signal-proxy security tests passed"

echo "== 3. cli-bridge-server + hs-cli-shim contract =="
python3 -I -B - <<'PY'
import os, shutil, socket, subprocess, sys, tempfile, time

s = socket.socket(); s.bind(("127.0.0.1", 0)); port = s.getsockname()[1]; s.close()
token = "test-secret-bridge-token"
env_srv = os.environ.copy()
env_srv.update({
    "CLI_BIN": "/bin/echo",
    "CLI_PORT": str(port),
    "CLI_DENY_SUBCOMMANDS": "auth,logout",
    "HS_BRIDGE_TOKEN": token,
    "HS_ALLOWED_CLIENT_IP": "127.0.0.1",
})
srv = subprocess.Popen([sys.executable, "-I", "-B", "examples/sidecars/cli-bridge/cli-bridge-server.py"], env=env_srv, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
try:
    ready = False
    for _ in range(50):
        try:
            with socket.create_connection(("127.0.0.1", port), timeout=0.2):
                ready = True
                break
        except OSError:
            time.sleep(0.1)
    assert ready, "cli-bridge-server did not bind port"
    with tempfile.TemporaryDirectory() as td:
        shim = os.path.join(td, "gog")
        shutil.copy("base/bin/hs-cli-shim", shim)
        os.chmod(shim, 0o755)
        base_env = os.environ.copy()
        base_env["HS_CLI_SHIM_GOG"] = f"http://127.0.0.1:{port}/exec"

        p0 = subprocess.run([shim, "gmail", "list"], env=base_env, capture_output=True, text=True)
        assert p0.returncode == 126 and "401" in p0.stderr, p0

        authed = dict(base_env, HS_CLI_TOKEN_GOG=token)
        p1 = subprocess.run([shim, "gmail", "search", "auth"], env=authed, capture_output=True, text=True)
        assert p1.returncode == 0 and p1.stdout.strip() == "gmail search auth", p1

        for argv in (["auth", "export"], ["--json", "auth", "export"], ["--account", "me@x.com", "auth", "export"]):
            px = subprocess.run([shim, *argv], env=authed, capture_output=True, text=True)
            assert px.returncode == 126 and "403" in px.stderr, (argv, px)
finally:
    srv.terminate(); srv.wait(timeout=5)
PY
pass "cli-bridge + hs-cli-shim auth & policy tests passed"

echo "== 4. sidecar parser, check_tar_safe, env_set symlink guard =="
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
# shellcheck source=base/bin/hermes-signal-lib
. "$ROOT/base/bin/hermes-signal-lib"

HS_SIDECARS_DIR="$tmp/etc"
HS_PERSIST_SIDECARS_DIR="$tmp/var"
mkdir -p "$HS_SIDECARS_DIR" "$HS_PERSIST_SIDECARS_DIR"
cat > "$HS_SIDECARS_DIR/gog.conf" <<'EOF'
IMAGE=docker.io/test/gog:latest   # inline comment
USER=1002:1002
DATA_MOUNT=/data # trailing comment
CLI_SHIM=gog
EOF
sidecar_load gog
[ "$SC_IMAGE" = "docker.io/test/gog:latest" ] || fail "inline comment strip IMAGE"
[ "$SC_DATA_MOUNT" = "/data" ] || fail "inline comment strip DATA_MOUNT"
[ "$SC_PORT" = "8080" ] || fail "default CLI_SHIM port"

printf 'IMAGE=alpine\nUNKNOWN_KEY=foo\n' > "$tmp/bad-key.conf"
assert_fails "unknown sidecar key" sidecar_load bad "$tmp/bad-key.conf"

printf 'IMAGE=alpine\nIMAGE=ubuntu\n' > "$tmp/bad-dup.conf"
assert_fails "duplicate singleton key" sidecar_load bad "$tmp/bad-dup.conf"

printf 'IMAGE=alpine\nUSER=0:0\n' > "$tmp/bad-root.conf"
assert_fails "root sidecar user" sidecar_load bad "$tmp/bad-root.conf"

printf 'IMAGE=alpine\nENV=LD_PRELOAD=/evil.so\n' > "$tmp/bad-env.conf"
assert_fails "reserved ENV key" sidecar_load bad "$tmp/bad-env.conf"

printf 'IMAGE=alpine\nCLI_SHIM=..\n' > "$tmp/bad-dot.conf"
assert_fails "dotdot CLI_SHIM" sidecar_load bad "$tmp/bad-dot.conf"

printf 'IMAGE=alpine\nCLI_SHIM=foo-bar\nCLI_SHIM=foo_bar\n' > "$tmp/bad-collide.conf"
assert_fails "colliding CLI_SHIM" sidecar_load bad "$tmp/bad-collide.conf"

python3 -I -B - "$tmp" <<'PY'
import io, sys, tarfile
td = sys.argv[1]
def make_tar(path, members):
    with tarfile.open(path, "w:gz") as tf:
        for info, data in members:
            tf.addfile(info, io.BytesIO(data) if data is not None else None)
ok_info = tarfile.TarInfo("state/config.yaml"); ok_info.size = 4
make_tar(f"{td}/ok.tgz", [(ok_info, b"a: 1")])
sym_info = tarfile.TarInfo("evil"); sym_info.type = tarfile.SYMTYPE; sym_info.linkname = "/etc/passwd"
make_tar(f"{td}/sym.tgz", [(sym_info, None)])
trav_info = tarfile.TarInfo("../escape"); trav_info.size = 1
make_tar(f"{td}/trav.tgz", [(trav_info, b"x")])
abs_info = tarfile.TarInfo("/etc/evil"); abs_info.size = 1
make_tar(f"{td}/abs.tgz", [(abs_info, b"x")])
# Truncated gzip archive must fail cleanly without a Python traceback.
raw_ok = open(f"{td}/ok.tgz", "rb").read()
open(f"{td}/trunc.tgz", "wb").write(raw_ok[: max(1, len(raw_ok) // 2)])
PY
check_tar_safe "$tmp/ok.tgz" || fail "clean tar rejected"
assert_fails "symlink tar" check_tar_safe "$tmp/sym.tgz"
assert_fails "traversal tar" check_tar_safe "$tmp/trav.tgz"
assert_fails "absolute tar" check_tar_safe "$tmp/abs.tgz"
trunc_err="$(check_tar_safe "$tmp/trunc.tgz" 2>&1 || true)"
assert_fails "truncated gzip tar" check_tar_safe "$tmp/trunc.tgz"
echo "$trunc_err" | grep -q "Traceback" && fail "truncated gzip printed traceback" || true

HERMES_HOME="$tmp/home"
HERMES_ENV_FILE="$HERMES_HOME/.env"
mkdir -p "$HERMES_HOME"
printf 'SENSITIVE=1\n' > "$tmp/target"
ln -s "$tmp/target" "$HERMES_ENV_FILE"
env_set FOO bar
[ ! -L "$HERMES_ENV_FILE" ] || fail "env_set left symlink"
grep -q '^FOO=bar$' "$HERMES_ENV_FILE" || fail "env_set did not write key"
[ "$(cat "$tmp/target")" = "SENSITIVE=1" ] || fail "env_set modified symlink target"
pass "sidecar parser, check_tar_safe, and env_set symlink guard passed"

echo "== 5. Real create_hermes & common_flags execution (mocked docker) =="
bash -uo pipefail -c '
  tmp="$1"; root="$2"
  mkdir -p "$tmp/mockbin" "$tmp/home" "$tmp/ws" "$tmp/etc-sc" "$tmp/var-sc" "$tmp/tokens"
  cat > "$tmp/mockbin/docker" <<'"'"'MOCK'"'"'
#!/bin/bash
if [ "$1" = "create" ]; then
  printf "%s\n" "$@" > "$MOCK_DOCKER_ARGS"
  echo "mock-container-id"
  exit 0
fi
exit 0
MOCK
  chmod +x "$tmp/mockbin/docker"

  # Source only function definitions from hermes-containers (stop before case dispatch).
  sed "/^case \"\${1:-status}\" in/,\$d" "$root/base/bin/hermes-containers" \
    | sed "s|\\. /opt/hermes-signal/bin/hermes-signal-lib|. \"$root/base/bin/hermes-signal-lib\"|" \
    > "$tmp/hc-funcs.sh"

  export MOCK_DOCKER_ARGS="$tmp/docker-args.txt"
  export HOME="$tmp/home"
  export HERMES_HOME="$tmp/home/.hermes"
  export WORKSPACE_DIR="$tmp/ws"
  export HTTPS_PROXY="http://192.0.2.1:8889"
  unset NO_PROXY no_proxy || true
  export GH_TOKEN="gho_sbxproxy_test_placeholder"
  mkdir -p "$HERMES_HOME"

  # shellcheck disable=SC1090
  . "$tmp/hc-funcs.sh"
  export PATH="$tmp/mockbin:$PATH"
  as_root() { "$@"; }
  HS_SIDECARS_DIR="$tmp/etc-sc"
  HS_PERSIST_SIDECARS_DIR="$tmp/var-sc"
  HS_SIDECAR_TOKEN_DIR="$tmp/tokens"

  # 5a. Zero sidecars: create_hermes must succeed and format NO_PROXY with comma + static IP
  create_hermes "example/hermes:test" || exit 1
  grep -q "^NO_PROXY=localhost,127.0.0.1,signal,hermes,browser,172.30.0.10,172.30.0.11,172.30.0.12,gateway.docker.internal$" "$MOCK_DOCKER_ARGS" || exit 1
  grep -q "^172.30.0.10$" "$MOCK_DOCKER_ARGS" || exit 1
  grep -q "^GH_TOKEN$" "$MOCK_DOCKER_ARGS" || exit 1
  grep -q "^GITHUB_TOKEN$" "$MOCK_DOCKER_ARGS" || exit 1

  # 5b. With sidecar shim: create_hermes must succeed and include sidecar in NO_PROXY
  cat > "$tmp/etc-sc/gog.conf" <<EOF
IMAGE=docker.io/test/gog:latest
CLI_SHIM=gog
EOF
  create_hermes "example/hermes:test" || exit 1
  grep -q "^NO_PROXY=localhost,127.0.0.1,signal,hermes,browser,172.30.0.10,172.30.0.11,172.30.0.12,gog,gateway.docker.internal$" "$MOCK_DOCKER_ARGS" || exit 1
' _ "$tmp" "$ROOT"
pass "real create_hermes + common_flags passed with 0 and 1 sidecars"

echo "All unit & security contract tests passed!"
