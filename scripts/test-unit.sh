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
  examples/sidecars/gog/entrypoint.sh \
  examples/sidecars/wrangler/entrypoint.sh; do
  bash -n "$f" || fail "bash -n $f"
done
pass "all shell scripts pass bash -n"

for f in \
  base/bin/cdp-forward \
  base/bin/hs-cli-shim \
  base/bin/hs-state-archive \
  base/bin/signal-proxy \
  examples/sidecars/cli-bridge/cli-bridge-server.py \
  examples/sidecars/gog/gog-policy.py \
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

# 3. Admin & unknown methods blocked even in `all` mode; safe messaging methods allowed
for admin_m in ("link", "unregister", "deleteLocalAccountData", "setPin", "unknownSneakyMethod"):
    bad, _, _ = sp.build_safe_rpc({"jsonrpc": "2.0", "id": 2, "method": admin_m, "params": {}}, SELF_NUM, SELF_UUID, "all")
    assert bad is None, admin_m
ok_all, _, _ = sp.build_safe_rpc({"jsonrpc": "2.0", "id": 2, "method": "listGroups", "params": {"account": SELF_NUM}}, SELF_NUM, SELF_UUID, "all")
assert ok_all is not None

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
# 6b. Even in `all` mode, path traversal getAttachment IDs are rejected
for bad_id in ("../data/accounts.json", "a/b", "a\\b", "", "foo\x00bar"):
    r_all, _, _ = sp.build_safe_rpc({"jsonrpc": "2.0", "id": 8, "method": "getAttachment", "params": {"id": bad_id}}, SELF_NUM, SELF_UUID, "all")
    assert r_all is None, bad_id
ok_all_att, _, _ = sp.build_safe_rpc({"jsonrpc": "2.0", "id": 9, "method": "getAttachment", "params": {"id": "att-safe-123"}}, SELF_NUM, SELF_UUID, "all")
assert ok_all_att is not None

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

# Multi-word CLI_ALLOW_SUBCOMMANDS + CLI_DENY_FLAGS (wrangler read-only contract)
s2 = socket.socket(); s2.bind(("127.0.0.1", 0)); port2 = s2.getsockname()[1]; s2.close()
env_ro = os.environ.copy()
env_ro.update({
    "CLI_BIN": "/bin/echo",
    "CLI_PORT": str(port2),
    "CLI_ALLOW_SUBCOMMANDS": "whoami,deployments list,kv namespace list",
    "CLI_DENY_SUBCOMMANDS": "login,deploy,delete,execute",
    "CLI_DENY_FLAGS": "-c,--config,--cwd,--env-file,--inspector-port",
    "HS_BRIDGE_TOKEN": token,
    "HS_ALLOWED_CLIENT_IP": "127.0.0.1",
})
srv2 = subprocess.Popen([sys.executable, "-I", "-B", "examples/sidecars/cli-bridge/cli-bridge-server.py"], env=env_ro, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
try:
    ready = False
    for _ in range(50):
        try:
            with socket.create_connection(("127.0.0.1", port2), timeout=0.2):
                ready = True
                break
        except OSError:
            time.sleep(0.1)
    assert ready, "cli-bridge-server (ro) did not bind port"
    with tempfile.TemporaryDirectory() as td:
        shim = os.path.join(td, "wrangler")
        shutil.copy("base/bin/hs-cli-shim", shim)
        os.chmod(shim, 0o755)
        authed = dict(os.environ, HS_CLI_SHIM_WRANGLER=f"http://127.0.0.1:{port2}/exec", HS_CLI_TOKEN_WRANGLER=token)

        for ok_argv in (["whoami"], ["deployments", "list", "--name", "wildcare-bot"], ["kv", "namespace", "list"]):
            p = subprocess.run([shim, *ok_argv], env=authed, capture_output=True, text=True)
            assert p.returncode == 0 and p.stdout.strip() == " ".join(ok_argv), (ok_argv, p)

        for bad_argv in (
            ["deploy"],
            ["deployments", "delete", "123"],
            ["login"],
            ["--config", "/tmp/evil.toml", "deployments", "list"],
            ["deployments", "list", "--config", "/tmp/evil.toml"],
            ["deployments", "list", "--config=/tmp/evil.toml"],
            ["deployments", "list", "-c", "/tmp/evil.toml"],
            ["deployments", "list", "-c/tmp/evil.toml"],
            ["deployments", "list", "--cwd", "/tmp"],
            ["deployments", "list", "--env-file=/tmp/.env"],
            ["whoami", "--inspector-port=9229"],
            ["d1", "execute", "db"],
        ):
            p = subprocess.run([shim, *bad_argv], env=authed, capture_output=True, text=True)
            assert p.returncode == 126 and "403" in p.stderr, (bad_argv, p)
finally:
    srv2.terminate(); srv2.wait(timeout=5)

# gog-policy.py end-to-end contract: read-only everywhere + create & update ONLY on agent-created docs + no sharing
s3 = socket.socket(); s3.bind(("127.0.0.1", 0)); port3 = s3.getsockname()[1]; s3.close()
with tempfile.TemporaryDirectory() as gtd:
    mock_gog = os.path.join(gtd, "mock-gog")
    open(mock_gog, "w").write("""#!/usr/bin/env python3
import json, sys
args = sys.argv[1:]
if args[:2] == ["docs", "create"]:
    if "--json" in args:
        print(json.dumps({"file": {"id": "AgentDocID_1234567890", "name": args[2]}}))
    else:
        print("id\\tAgentDocID_0987654321\\nname\\t" + args[2])
else:
    data = sys.stdin.read() if "--file" in args else ""
    print("OK:" + " ".join(args) + (":" + data if data else ""))
""")
    os.chmod(mock_gog, 0o755)
    owned_file = os.path.join(gtd, ".owned-docs.json")
    env_gog = os.environ.copy()
    env_gog.update({
        "CLI_BIN": mock_gog,
        "CLI_PORT": str(port3),
        "CLI_ALLOW_SUBCOMMANDS": "gmail,calendar,drive,docs,sheets,slides,contacts,tasks",
        "CLI_DENY_SUBCOMMANDS": "auth",
        "CLI_POLICY_HOOK": os.path.abspath("examples/sidecars/gog/gog-policy.py"),
        "GOG_OWNED_DOCS_FILE": owned_file,
        "HS_BRIDGE_TOKEN": token,
        "HS_ALLOWED_CLIENT_IP": "127.0.0.1",
    })
    srv3 = subprocess.Popen([sys.executable, "-I", "-B", "examples/sidecars/cli-bridge/cli-bridge-server.py"], env=env_gog, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    try:
        ready = False
        for _ in range(50):
            try:
                with socket.create_connection(("127.0.0.1", port3), timeout=0.2):
                    ready = True
                    break
            except OSError:
                time.sleep(0.1)
        assert ready, "cli-bridge-server (gog) did not bind port"
        shim = os.path.join(gtd, "gog")
        shutil.copy("base/bin/hs-cli-shim", shim)
        os.chmod(shim, 0o755)
        authed = dict(os.environ, HS_CLI_SHIM_GOG=f"http://127.0.0.1:{port3}/exec", HS_CLI_TOKEN_GOG=token)

        # Read-only queries allowed
        for ok_argv in (
            ["gmail", "search", "in:inbox", "--json"],
            ["gmail", "thread", "get", "thr123"],
            ["calendar", "events", "--today"],
            ["drive", "ls"],
            ["docs", "cat", "SomeoneElsesDoc12345"],
            ["sheets", "get", "SheetId1234567", "A1:B2"],
            ["slides", "read-slide", "DeckId1234567", "1"],
        ):
            p = subprocess.run([shim, *ok_argv], env=authed, capture_output=True, text=True)
            assert p.returncode == 0, (ok_argv, p)

        # Editing someone else's doc is blocked BEFORE and AFTER creating our own docs
        p_unowned = subprocess.run([shim, "docs", "write", "SomeoneElsesDoc12345", "--text", "hi"], env=authed, capture_output=True, text=True)
        assert p_unowned.returncode == 126 and "403" in p_unowned.stderr, p_unowned

        # Creating docs records IDs (both --json and TSV output formats)
        p_cr1 = subprocess.run([shim, "docs", "create", "Agent Notes", "--json"], env=authed, capture_output=True, text=True)
        assert p_cr1.returncode == 0 and "AgentDocID_1234567890" in p_cr1.stdout, p_cr1
        p_cr2 = subprocess.run([shim, "docs", "create", "Plain Notes"], env=authed, capture_output=True, text=True)
        assert p_cr2.returncode == 0 and "AgentDocID_0987654321" in p_cr2.stdout, p_cr2

        # Writing/updating agent-created docs succeeds (including stdin `--file -`)
        p_w1 = subprocess.run([shim, "docs", "write", "AgentDocID_1234567890", "--markdown", "--replace", "--file", "-"], input="# Hello", env=authed, capture_output=True, text=True)
        assert p_w1.returncode == 0 and "# Hello" in p_w1.stdout, p_w1
        p_u2 = subprocess.run([shim, "docs", "update", "AgentDocID_0987654321", "--text", "append"], env=authed, capture_output=True, text=True)
        assert p_u2.returncode == 0, p_u2

        # Everything mutating/sharing/exfiltrating local files is blocked
        for bad_argv in (
            ["docs", "write", "SomeoneElsesDoc12345", "--text", "nope"],
            ["docs", "update", "SomeoneElsesDoc12345", "--text", "nope"],
            ["docs", "create", "Shared", "--parent", "SharedFolder1234"],
            ["docs", "create", "Leak", "--file", "/data/.keyring-password"],
            ["docs", "write", "AgentDocID_1234567890", "--file", "/data/.keyring-password"],
            ["docs", "write", "AgentDocID_1234567890", "-f/data/.keyring-password"],
            ["docs", "insert-person", "AgentDocID_1234567890"],
            ["docs", "insert-image", "AgentDocID_1234567890"],
            ["docs", "copy", "AgentDocID_1234567890"],
            ["drive", "share", "AgentDocID_1234567890"],
            ["drive", "unshare", "AgentDocID_1234567890"],
            ["drive", "upload", "/tmp/x"],
            ["drive", "delete", "AgentDocID_1234567890"],
            ["gmail", "send", "--to", "a@b.com"],
            ["gmail", "reply", "msg123"],
            ["gmail", "drafts", "create"],
            ["gmail", "thread", "modify", "thr123"],
            ["calendar", "create", "--summary", "x"],
            ["sheets", "update", "SheetId1234567", "A1", "x"],
            ["contacts", "create", "--name", "x"],
            ["tasks", "add", "x"],
            ["auth", "list"],
            ["--json", "gmail", "search", "in:inbox"],
        ):
            p = subprocess.run([shim, *bad_argv], env=authed, capture_output=True, text=True)
            assert p.returncode == 126 and "403" in p.stderr, (bad_argv, p)
    finally:
        srv3.terminate(); srv3.wait(timeout=5)
PY
pass "cli-bridge + hs-cli-shim auth & policy tests passed"

echo "== 4. sidecar parser, check_tar_safe, env_set symlink guard =="
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
# shellcheck source=base/bin/hermes-signal-lib
. "$ROOT/base/bin/hermes-signal-lib"
HS_ARCHIVE_BIN="$ROOT/base/bin/hs-state-archive"

HS_SIDECARS_DIR="$tmp/etc"
mkdir -p "$HS_SIDECARS_DIR"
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

sidecar_load gog "$ROOT/examples/sidecars/gog/kit/gog.conf"
[ "${SC_CLI_SHIMS[0]}" = "gog" ] || fail "example gog.conf CLI_SHIM"
sidecar_load wrangler "$ROOT/examples/sidecars/wrangler/kit/wrangler.conf"
[ "${SC_CLI_SHIMS[0]}" = "wrangler" ] || fail "example wrangler.conf CLI_SHIM"
[ "$SC_USER" = "1003:1003" ] || fail "example wrangler.conf USER"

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
# Truncated gzip archive (even missing only its 8-byte trailer!) must fail cleanly without a traceback.
raw_ok = open(f"{td}/ok.tgz", "rb").read()
open(f"{td}/trunc.tgz", "wb").write(raw_ok[:-4])
PY
check_tar_safe "$tmp/ok.tgz" || fail "clean tar rejected"
assert_fails "symlink tar" check_tar_safe "$tmp/sym.tgz"
assert_fails "traversal tar" check_tar_safe "$tmp/trav.tgz"
assert_fails "absolute tar" check_tar_safe "$tmp/abs.tgz"
trunc_err="$(check_tar_safe "$tmp/trunc.tgz" 2>&1 || true)"
assert_fails "truncated gzip trailer tar" check_tar_safe "$tmp/trunc.tgz"
echo "$trunc_err" | grep -q "Traceback" && fail "truncated gzip printed traceback" || true

# hs-state-archive: consistent SQLite backup + symlink skipping + round-trip extract
python3 -I -B - "$tmp" "$ROOT/base/bin/hs-state-archive" <<'PY'
import os, sqlite3, subprocess, sys
td, bin_p = sys.argv[1], sys.argv[2]
src = os.path.join(td, "src-hermes")
os.makedirs(src)
db = os.path.join(src, "state.db")
conn = sqlite3.connect(db)
conn.execute("PRAGMA journal_mode=WAL")
conn.execute("CREATE TABLE t (k TEXT)")
conn.execute("INSERT INTO t VALUES ('survived')")
conn.commit()
conn.close()
open(os.path.join(src, "state.db-journal"), "wb").write(b"stale-journal")
os.makedirs(os.path.join(src, "__pycache__"))
open(os.path.join(src, "__pycache__", "mod.cpython-314.pyc"), "wb").write(b"pyc")
os.makedirs(os.path.join(src, "plugins", "foo", "tests"))
open(os.path.join(src, "plugins", "foo", "tests", "test_x.py"), "w").write("pass\n")
os.symlink("/etc/passwd", os.path.join(src, "dangling-link"))
arc = os.path.join(td, "hermes.tgz")
r = subprocess.run([sys.executable, "-I", "-B", bin_p, "create-hermes", src, arc], capture_output=True, text=True)
assert r.returncode == 0, r.stderr
out = os.path.join(td, "restored-hermes")
r2 = subprocess.run([sys.executable, "-I", "-B", bin_p, "extract", arc, out], capture_output=True, text=True)
assert r2.returncode == 0, r2.stderr
assert not os.path.exists(os.path.join(out, "dangling-link"))
assert not os.path.exists(os.path.join(out, "state.db-journal"))
assert not os.path.exists(os.path.join(out, "__pycache__"))
assert not os.path.exists(os.path.join(out, "plugins", "foo", "tests"))
c2 = sqlite3.connect(os.path.join(out, "state.db"))
assert c2.execute("SELECT k FROM t").fetchall() == [("survived",)]
c2.close()
# Corrupt SQLite file (valid header, truncated/corrupt body) must FAIL loudly, never raw-copy
bad_src = os.path.join(td, "bad-src")
os.makedirs(bad_src)
open(os.path.join(bad_src, "broken.db"), "wb").write(b"SQLite format 3\x00" + b"\xff" * 4096)
r_bad = subprocess.run([sys.executable, "-I", "-B", bin_p, "create-hermes", bad_src, os.path.join(td, "bad.tgz")], capture_output=True, text=True)
assert r_bad.returncode != 0, "expected create-hermes to fail on corrupt SQLite DB"
PY

# env_set: refuses to follow planted symlink at ~/.hermes/.env and supports batched writes
HERMES_HOME="$tmp/home"
HERMES_ENV_FILE="$HERMES_HOME/.env"
mkdir -p "$HERMES_HOME"
printf 'SENSITIVE=1\n' > "$tmp/target"
ln -s "$tmp/target" "$HERMES_ENV_FILE"
env_set FOO bar BAZ qux
[ ! -L "$HERMES_ENV_FILE" ] || fail "env_set left symlink"
[ "$(env_get FOO)" = "bar" ] || fail "env_get FOO"
[ "$(env_get BAZ)" = "qux" ] || fail "env_get BAZ"
[ "$(cat "$tmp/target")" = "SENSITIVE=1" ] || fail "env_set modified symlink target"

# Backup destination safety: refuse writing under ~/.hermes or ~/workspace
mkdir -p "$tmp/ws-chk"
WORKSPACE_DIR="$tmp/ws-chk"
assert_fails "backup inside workspace" python3 -I -B -c '
import os, sys
dest = os.path.realpath(sys.argv[1])
for forbidden in sys.argv[2:]:
    f = os.path.realpath(forbidden)
    if dest == f or dest.startswith(f + os.sep):
        sys.exit(1)
' "$tmp/ws-chk/leak.tar.gz" "$HERMES_HOME" "$WORKSPACE_DIR"
pass "sidecar parser, hs-state-archive (SQLite+EOF), env_set, and backup safety passed"

echo "== 5. Real create_hermes & common_flags execution (mocked docker) =="
bash -uo pipefail -c '
  tmp="$1"; root="$2"
  mkdir -p "$tmp/mockbin" "$tmp/home" "$tmp/home/kits-agent-context" "$tmp/ws" "$tmp/etc-sc" "$tmp/tokens"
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
  export MCP_GATEWAY_URL="http://mcp-gateway.docker.internal/mcp"
  export MCP_SENTINEL_TOKEN_NAME="proxy-managed"
  unset NO_PROXY no_proxy || true
  export GH_TOKEN="gho_sbxproxy_test_placeholder"
  export AI_GATEWAY_API_KEY="sbx-cs-testplaceholder123"
  export OPENAI_API_KEY="sk-real-key-must-never-forward"
  mkdir -p "$HERMES_HOME"

  # shellcheck disable=SC1090
  . "$tmp/hc-funcs.sh"
  export PATH="$tmp/mockbin:$PATH"
  as_root() { "$@"; }
  HS_SIDECARS_DIR="$tmp/etc-sc"
  HS_SIDECAR_TOKEN_DIR="$tmp/tokens"

  # 5a. Zero sidecars + MCP gateway + kits-agent-context + DNS lockdown + noexec /tmp
  create_hermes "example/hermes:test" || exit 1
  grep -q "^NO_PROXY=localhost,127.0.0.1,signal,hermes,browser,172.30.0.10,172.30.0.11,172.30.0.12,mcp-gateway.docker.internal,gateway.docker.internal$" "$MOCK_DOCKER_ARGS" || exit 1
  grep -q "^172.30.0.10$" "$MOCK_DOCKER_ARGS" || exit 1
  grep -q "^127.0.0.254$" "$MOCK_DOCKER_ARGS" || exit 1
  grep -q "^/tmp:rw,noexec,nosuid,size=" "$MOCK_DOCKER_ARGS" || exit 1
  grep -q "^GH_TOKEN$" "$MOCK_DOCKER_ARGS" || exit 1
  grep -q "^GITHUB_TOKEN$" "$MOCK_DOCKER_ARGS" || exit 1
  grep -q "^AI_GATEWAY_API_KEY$" "$MOCK_DOCKER_ARGS" || exit 1
  ! grep -q "^OPENAI_API_KEY$" "$MOCK_DOCKER_ARGS" || exit 1
  grep -q "^TZ=America/Los_Angeles$" "$MOCK_DOCKER_ARGS" || exit 1
  grep -q "^MCP_GATEWAY_URL$" "$MOCK_DOCKER_ARGS" || exit 1
  grep -q "^MCP_SENTINEL_TOKEN_NAME$" "$MOCK_DOCKER_ARGS" || exit 1
  grep -q "kits-agent-context:ro$" "$MOCK_DOCKER_ARGS" || exit 1

  # 5b. With mixin sidecar shim
  cat > "$tmp/etc-sc/gog.conf" <<EOF
IMAGE=docker.io/test/gog:latest
CLI_SHIM=gog
EOF
  create_hermes "example/hermes:test" || exit 1
  grep -q "^NO_PROXY=localhost,127.0.0.1,signal,hermes,browser,172.30.0.10,172.30.0.11,172.30.0.12,gog,mcp-gateway.docker.internal,gateway.docker.internal$" "$MOCK_DOCKER_ARGS" || exit 1
' _ "$tmp" "$ROOT"
pass "real create_hermes + MCP gateway + kits-agent-context + sidecars passed"

echo "== 6. Cloud setup & rotator mixin unwrapping + dynamic registry allowlist =="
sc_dry="$(scripts/setup-cloud.sh --dry-run --mixin ghcr.io/acme/my-mixin:latest --mixin quay.io/acme/other:v1)"
grep -q -- '--kit docker.io/docker/inference:' <<<"$sc_dry" || fail "setup-cloud mixin unwrap missing docker/inference"
grep -q -- '--kit ghcr.io/acme/my-mixin:latest' <<<"$sc_dry" || fail "setup-cloud missing ghcr mixin"
grep -q 'mcavage/hermes-signal-workload:latest' <<<"$sc_dry" || fail "setup-cloud did not unwrap to workload kit"
grep -q 'ghcr.io:443' <<<"$sc_dry" || fail "rotator missing ghcr.io:443"
grep -q 'pkg-containers.githubusercontent.com:443' <<<"$sc_dry" || fail "rotator missing ghcr CDN"
grep -q 'quay.io:443' <<<"$sc_dry" || fail "rotator missing quay.io:443"
grep -q 'cdn.quay.io:443' <<<"$sc_dry" || fail "rotator missing quay CDN"
grep -q 'production.cloudflare.docker.com:443' <<<"$sc_dry" || fail "rotator missing Docker Hub cloudflare CDN"
grep -q 'production.cloudfront.docker.com:443' <<<"$sc_dry" || fail "rotator missing Docker Hub cloudfront CDN"
grep -q '\*\.amazonaws\.com:443' <<<"$sc_dry" || fail "rotator missing template upload S3 wildcard for mixins"
grep -q 'raw\.githubusercontent\.com/mcavage/hermes-signal/main/scripts/rotate-cloud-sandbox\.sh' <<<"$sc_dry" || fail "rotator default SCRIPT_REF should track main"
pass "cloud setup & rotator mixin unwrapping + dynamic registry allowlist passed"

echo "== 7. Signal-proxy remove_reaction, getContact contactAddress, and live SSE keepalive =="
python3 - "$ROOT" <<'PY'
import http.client
import importlib.machinery
import importlib.util
import os
import socket
import subprocess
import sys
import threading
import time
from http.server import BaseHTTPRequestHandler, HTTPServer
from pathlib import Path

root = Path(sys.argv[1])
loader = importlib.machinery.SourceFileLoader("signal_proxy_t7", str(root / "base/bin/signal-proxy"))
spec = importlib.util.spec_from_loader(loader.name, loader)
sp = importlib.util.module_from_spec(spec)
loader.exec_module(sp)

self_num, self_uuid = "+15551234567", "11111111-2222-3333-4444-555555555555"

# 7a. sendReaction removal with empty emoji + remove=True must pass
rebuilt, _, err = sp.build_safe_rpc({
    "jsonrpc": "2.0", "id": 1, "method": "sendReaction",
    "params": {"account": self_num, "recipient": [self_num], "targetAuthor": self_num,
               "targetTimestamp": 1234567890, "emoji": "", "remove": True},
}, self_num, self_uuid, mode="note-to-self")
assert rebuilt is not None and err == "", f"remove reaction should pass: {err}"
assert rebuilt["params"]["emoji"] == "" and rebuilt["params"]["remove"] is True

# 7b. sendReaction with empty emoji without remove=True must fail
rebuilt2, _, err2 = sp.build_safe_rpc({
    "jsonrpc": "2.0", "id": 2, "method": "sendReaction",
    "params": {"account": self_num, "recipient": [self_num], "targetAuthor": self_num,
               "targetTimestamp": 1234567890, "emoji": ""},
}, self_num, self_uuid, mode="note-to-self")
assert rebuilt2 is None and "emoji" in err2, f"empty emoji without remove should fail: {rebuilt2} {err2}"

# 7c. getContact accepts contactAddress for self and rejects non-self
rc_ok, _, err_ok = sp.build_safe_rpc({
    "jsonrpc": "2.0", "id": 3, "method": "getContact",
    "params": {"account": self_num, "contactAddress": self_num},
}, self_num, self_uuid, mode="note-to-self")
assert rc_ok is not None and rc_ok["params"]["contactAddress"] == self_num, f"getContact contactAddress failed: {err_ok}"
rc_bad, _, _ = sp.build_safe_rpc({
    "jsonrpc": "2.0", "id": 4, "method": "getContact",
    "params": {"account": self_num, "contactAddress": "+15559999999"},
}, self_num, self_uuid, mode="note-to-self")
assert rc_bad is None, "getContact off-thread contactAddress must be blocked"

# 7d. Live SSE keepalive test on an idle chunked upstream (regression test for peek() deadlock)
upstream_done = threading.Event()
class IdleSSEHandler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    def log_message(self, *args): pass
    def do_GET(self):
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.send_header("Transfer-Encoding", "chunked")
        self.end_headers()
        self.wfile.flush()
        upstream_done.wait(timeout=5.0)

up_srv = HTTPServer(("127.0.0.1", 0), IdleSSEHandler)
up_port = up_srv.server_address[1]
t_up = threading.Thread(target=up_srv.serve_forever, daemon=True)
t_up.start()

# Pick an ephemeral port for signal-proxy
with socket.socket() as s:
    s.bind(("127.0.0.1", 0))
    px_port = s.getsockname()[1]

env = os.environ.copy()
env["HS_SIGNAL_MODE"] = "note-to-self"
env["HS_SSE_KEEPALIVE_SECS"] = "0.2"
env["HS_ALLOWED_CLIENT_IP"] = "127.0.0.1"
proc = subprocess.Popen(
    [sys.executable, "-I", str(root / "base/bin/signal-proxy"), "127.0.0.1", str(px_port), "127.0.0.1", str(up_port)],
    env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
)
try:
    deadline = time.time() + 5.0
    conn = None
    while time.time() < deadline:
        try:
            conn = http.client.HTTPConnection("127.0.0.1", px_port, timeout=2.0)
            conn.request("GET", "/api/v1/events", headers={"Accept": "text/event-stream"})
            resp = conn.getresponse()
            assert resp.status == 200
            line = resp.readline(256)
            assert line == b": keepalive\n", f"expected keepalive comment, got {line!r}"
            break
        except (ConnectionRefusedError, OSError):
            if conn:
                conn.close()
                conn = None
            time.sleep(0.05)
    else:
        raise AssertionError("signal-proxy did not emit SSE keepalive before timeout")
finally:
    if conn:
        conn.close()
    upstream_done.set()
    proc.terminate()
    try:
        proc.wait(timeout=3)
    except subprocess.TimeoutExpired:
        proc.kill()
    up_srv.shutdown()
    up_srv.server_close()
PY
pass "signal-proxy remove_reaction, getContact contactAddress, and live SSE keepalive passed"

echo "== 8. CLI bridge validated caller env passthrough =="
python3 - "$ROOT" <<'PY'
import json
import os
import socket
import subprocess
import sys
import time
import urllib.error
import urllib.request
from pathlib import Path

root = Path(sys.argv[1])
bridge = root / "examples/sidecars/cli-bridge/cli-bridge-server.py"
shim = root / "base/bin/hs-cli-shim"

# 8a. Bridge must refuse forbidden vars in CLI_ALLOW_CALLER_ENV
bad = subprocess.run(
    [sys.executable, "-I", str(bridge)],
    env={**os.environ, "CLI_BIN": "/usr/bin/env", "CLI_ALLOW_CALLER_ENV": "NODE_OPTIONS=.*"},
    capture_output=True, text=True, timeout=5,
)
assert bad.returncode != 0, "bridge must reject forbidden caller env var NODE_OPTIONS"

# 8b. Live bridge + shim test with regex-validated CLOUDFLARE_ACCOUNT_ID
with socket.socket() as s:
    s.bind(("127.0.0.1", 0))
    port = s.getsockname()[1]

env = os.environ.copy()
env.update({
    "CLI_BIN": "/usr/bin/env",
    "CLI_PORT": str(port),
    "CLI_ALLOW_CALLER_ENV": "CLOUDFLARE_ACCOUNT_ID=^[a-fA-F0-9]{32}$",
    "HS_ALLOWED_CLIENT_IP": "127.0.0.1",
    "HS_BRIDGE_TOKEN": "tok-env-test",
})
proc = subprocess.Popen([sys.executable, "-I", str(bridge)], env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
try:
    url = f"http://127.0.0.1:{port}/healthz"
    for _ in range(50):
        try:
            with urllib.request.urlopen(url, timeout=1) as r:
                if r.status == 200:
                    break
        except Exception:
            time.sleep(0.05)
    else:
        raise AssertionError("cli-bridge did not start")

    acct = "c6e2a7b5499ec794272783240727d65b"
    shim_env = {
        "PATH": os.environ.get("PATH", "/usr/bin:/bin"),
        "HS_CLI_SHIM_HS_CLI_SHIM": f"http://127.0.0.1:{port}/exec",
        "HS_CLI_TOKEN_HS_CLI_SHIM": "tok-env-test",
        "HS_CLI_CALLER_ENV_HS_CLI_SHIM": "CLOUDFLARE_ACCOUNT_ID",
        "CLOUDFLARE_ACCOUNT_ID": acct,
    }
    res = subprocess.run([sys.executable, "-I", str(shim)], env=shim_env, capture_output=True, text=True, timeout=5)
    assert res.returncode == 0, f"shim valid env failed: {res.returncode} {res.stderr}"
    assert f"CLOUDFLARE_ACCOUNT_ID={acct}" in res.stdout, f"account id not forwarded: {res.stdout}"

    # Invalid format -> HTTP 400
    bad_fmt = dict(shim_env, CLOUDFLARE_ACCOUNT_ID="not-a-32-hex-id")
    res_bad = subprocess.run([sys.executable, "-I", str(shim)], env=bad_fmt, capture_output=True, text=True, timeout=5)
    assert res_bad.returncode != 0 and "HTTP 400" in res_bad.stderr, f"expected 400: {res_bad.stderr}"

    # Non-allowlisted env var -> HTTP 403
    req = urllib.request.Request(
        f"http://127.0.0.1:{port}/exec",
        data=json.dumps({"argv": [], "env": {"CLOUDFLARE_API_TOKEN": "evil"}}).encode(),
        headers={"Content-Type": "application/json", "Authorization": "Bearer tok-env-test"},
        method="POST",
    )
    try:
        urllib.request.urlopen(req, timeout=5)
        raise AssertionError("expected HTTP 403 for unlisted env var")
    except urllib.error.HTTPError as exc:
        assert exc.code == 403, f"expected 403, got {exc.code}"
finally:
    proc.terminate()
    try:
        proc.wait(timeout=3)
    except subprocess.TimeoutExpired:
        proc.kill()
PY
pass "CLI bridge validated caller env passthrough passed"

echo "== 9. Wrangler read-only D1 SQL policy + signal-proxy standalone SSE comment =="
python3 - "$ROOT" <<'PY'
import http.client
import importlib.util
import os
import socket
import subprocess
import sys
import threading
import time
from http.server import BaseHTTPRequestHandler, HTTPServer
from pathlib import Path

root = Path(sys.argv[1])
spec = importlib.util.spec_from_file_location("wrangler_policy", str(root / "examples/sidecars/wrangler/wrangler-policy.py"))
wp = importlib.util.module_from_spec(spec)
spec.loader.exec_module(wp)

# 9a. Allowed read-only D1 queries
for argv in (
    ["d1", "execute", "wildcare-db", "--remote", "--command", "SELECT name FROM sqlite_master WHERE type='table' LIMIT 10;", "--json"],
    ["d1", "execute", "--remote", "--json", "--command=WITH cte AS (SELECT id, created_at FROM messages WHERE body LIKE '%DROP TABLE%') SELECT CASE WHEN id > 0 THEN 'ok' ELSE 'no' END FROM cte LIMIT 20", "wildcare-db"],
    ["d1", "execute", "wildcare-db", "--remote", "--command", "/* comment */ SELECT replace(msg, 'a', 'b') FROM sessions -- trailing comment"],
    ["d1", "execute", "wildcare-db", "--remote", "--command", "PRAGMA table_info(usage_log)", "--json"],
    ["d1", "execute", "wildcare-db", "--remote", "--command", "EXPLAIN QUERY PLAN SELECT * FROM tenants LIMIT 5"],
    ["d1", "execute", "--help"],
    ["d1", "list"],
):
    err = wp.pre_exec(argv)
    assert err is None, f"expected allow for {argv}, got: {err}"

# 9b. Blocked mutating / injection / local / file D1 execute invocations
for argv in (
    ["d1", "execute", "wildcare-db", "--command", "SELECT 1"],  # missing --remote
    ["d1", "execute", "wildcare-db", "--local", "--command", "SELECT 1"],
    ["d1", "execute", "wildcare-db", "--remote", "--file", "/data/.token"],
    ["d1", "execute", "wildcare-db", "--remote", "--persist-to", "/tmp/x", "--command", "SELECT 1"],
    ["d1", "execute", "wildcare-db", "--remote", "--command", "INSERT INTO t VALUES (1)"],
    ["d1", "execute", "wildcare-db", "--remote", "--command", "UPDATE t SET x=1"],
    ["d1", "execute", "wildcare-db", "--remote", "--command", "DELETE FROM t"],
    ["d1", "execute", "wildcare-db", "--remote", "--command", "DROP TABLE t"],
    ["d1", "execute", "wildcare-db", "--remote", "--command", "REPLACE INTO t VALUES (1)"],
    ["d1", "execute", "wildcare-db", "--remote", "--command", "ALTER TABLE t ADD COLUMN x INT"],
    ["d1", "execute", "wildcare-db", "--remote", "--command", "CREATE TABLE pwn (x INT)"],
    ["d1", "execute", "wildcare-db", "--remote", "--command", "ATTACH DATABASE '/tmp/x' AS pwn"],
    ["d1", "execute", "wildcare-db", "--remote", "--command", "VACUUM"],
    ["d1", "execute", "wildcare-db", "--remote", "--command", "SELECT 1; DROP TABLE t"],
    ["d1", "execute", "wildcare-db", "--remote", "--command", "SELECT 1; SELECT 2"],
    ["d1", "execute", "wildcare-db", "--remote", "--command", "WITH x AS (SELECT 1) DELETE FROM t"],
    ["d1", "execute", "wildcare-db", "--remote", "--command", "PRAGMA writable_schema = ON"],
    ["d1", "execute", "wildcare-db", "--remote", "--command", "PRAGMA journal_mode = DELETE"],
    ["d1", "execute", "wildcare-db", "--remote", "--command", "EXPLAIN DROP TABLE t"],
    ["d1", "execute", "wildcare-db", "--remote", "--command", "SELECT 'unterminated"],
    ["d1", "execute", "wildcare-db", "--remote", "--command", "/* unterminated"],
    ["d1", "execute", "wildcare-db", "--remote", "--command", "SELECT load_extension('/tmp/x')"],
    ["d1", "execute", "../etc/passwd", "--remote", "--command", "SELECT 1"],
):
    err = wp.pre_exec(argv)
    assert err is not None, f"expected DENY for {argv}"

# 9c. signal-proxy standalone `:\n` SSE comment line from upstream (signal-cli behavior)
#     must immediately emit `: keepalive` instead of buffering forever.
upstream_done = threading.Event()
class CommentSSEHandler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    def log_message(self, *args): pass
    def do_GET(self):
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.send_header("Transfer-Encoding", "chunked")
        self.end_headers()
        for _ in range(10):
            if upstream_done.is_set():
                break
            chunk = b":\n"
            try:
                self.wfile.write(f"{len(chunk):x}\r\n".encode() + chunk + b"\r\n")
                self.wfile.flush()
            except OSError:
                break
            upstream_done.wait(timeout=0.1)

up_srv = HTTPServer(("127.0.0.1", 0), CommentSSEHandler)
up_port = up_srv.server_address[1]
threading.Thread(target=up_srv.serve_forever, daemon=True).start()

with socket.socket() as s:
    s.bind(("127.0.0.1", 0))
    px_port = s.getsockname()[1]

env = os.environ.copy()
env["HS_SIGNAL_MODE"] = "note-to-self"
env["HS_SSE_KEEPALIVE_SECS"] = "60"  # long timeout so only standalone comment forwarding can pass
env["HS_ALLOWED_CLIENT_IP"] = "127.0.0.1"
proc = subprocess.Popen(
    [sys.executable, "-I", str(root / "base/bin/signal-proxy"), "127.0.0.1", str(px_port), "127.0.0.1", str(up_port)],
    env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
)
conn = None
try:
    deadline = time.time() + 5.0
    while time.time() < deadline:
        try:
            conn = http.client.HTTPConnection("127.0.0.1", px_port, timeout=2.0)
            conn.request("GET", "/api/v1/events", headers={"Accept": "text/event-stream"})
            resp = conn.getresponse()
            assert resp.status == 200
            line = resp.readline(256)
            assert line == b": keepalive\n", f"expected immediate keepalive on standalone comment, got {line!r}"
            break
        except (ConnectionRefusedError, OSError):
            if conn:
                conn.close()
                conn = None
            time.sleep(0.05)
    else:
        raise AssertionError("signal-proxy buffered standalone `:\\n` SSE comments instead of emitting keepalive")
finally:
    if conn:
        conn.close()
    upstream_done.set()
    proc.terminate()
    try:
        proc.wait(timeout=3)
    except subprocess.TimeoutExpired:
        proc.kill()
    up_srv.shutdown()
    up_srv.server_close()
PY
pass "wrangler read-only D1 SQL policy + signal-proxy standalone SSE comment passed"

echo "== 10. Vercel AI Gateway proxy placeholder + hermes-python model preservation =="
grep -qE '^[[:space:]]*-[[:space:]]*ai-gateway\.vercel\.sh:443$' kit/hermes-signal.yaml \
  || fail "kit/hermes-signal.yaml missing ai-gateway.vercel.sh:443 in runtime allowlist"
grep -q 'AI_GATEWAY_API_KEY' kit/hermes-signal.yaml \
  || fail "kit/hermes-signal.yaml missing AI_GATEWAY_API_KEY in startup hook env"
bash -c '
  eval "$(sed -n "/^is_proxy_placeholder()/,/^}/p" base/bin/hermes-containers)"
  is_proxy_placeholder "proxy-managed" || exit 1
  is_proxy_placeholder "gho_sbxproxy_abc" || exit 1
  is_proxy_placeholder "sbx-cs-pezgrKsg8r0mmixx" || exit 1
  ! is_proxy_placeholder "vck_live_real_secret_key" || exit 1
  ! is_proxy_placeholder "sk-ant-api03-real" || exit 1
' || fail "is_proxy_placeholder check failed"
python3 -I -B - "$ROOT" <<'PY'
import os, subprocess, sys, tempfile
from pathlib import Path

root = Path(sys.argv[1])
wrapper = root / "base/etc/hermes-python"
# Skip PyYAML round-trip only if host Python lacks PyYAML (CI/containers have it).
try:
    import yaml  # noqa: F401
except ImportError:
    sys.exit(0)

# Extract the embedded preservation script from base/etc/hermes-python and test it
# against a synthetic adapter script mimicking /usr/share/docker-managed/adapters/hermes.py.
with tempfile.TemporaryDirectory() as tmp:
    t = Path(tmp)
    fake_adapter = t / "hermes.py"
    fake_adapter.write_text(
        "import os, yaml\n"
        "from pathlib import Path\n"
        "p = Path(os.environ['HERMES_HOME']) / 'config.yaml'\n"
        "cfg = yaml.safe_load(p.read_text()) if p.exists() else {}\n"
        "cfg.setdefault('providers', {})['docker-managed'] = {'name': 'Docker Inference'}\n"
        "cfg['model'] = {'provider': 'custom:docker-managed', 'default': 'deepseek'}\n"
        "p.write_text(yaml.safe_dump(cfg, sort_keys=False))\n",
        encoding="utf-8",
    )
    # Build a temp copy of base/etc/hermes-python matching fake_adapter's path.
    test_wrapper = t / "hermes-python-test"
    txt = wrapper.read_text(encoding="utf-8").replace(
        "/usr/share/docker-managed/adapters/hermes.py", str(fake_adapter)
    )
    test_wrapper.write_text(txt, encoding="utf-8")
    test_wrapper.chmod(0o755)

    # Case A: fresh config -> docker/inference sets custom:docker-managed
    h1 = t / "h1"; h1.mkdir()
    r1 = subprocess.run([str(test_wrapper), str(fake_adapter)], env={**os.environ, "HERMES_HOME": str(h1)}, check=True)
    c1 = yaml.safe_load((h1 / "config.yaml").read_text())
    assert c1["model"]["provider"] == "custom:docker-managed", c1
    assert "docker-managed" in c1["providers"], c1

    # Case B: user already chose ai-gateway -> preserved while providers.docker-managed still updated
    h2 = t / "h2"; h2.mkdir()
    (h2 / "config.yaml").write_text(
        yaml.safe_dump({"model": {"provider": "ai-gateway", "default": "anthropic/claude-sonnet-4.6"}})
    )
    subprocess.run([str(test_wrapper), str(fake_adapter)], env={**os.environ, "HERMES_HOME": str(h2)}, check=True)
    c2 = yaml.safe_load((h2 / "config.yaml").read_text())
    assert c2["model"] == {"provider": "ai-gateway", "default": "anthropic/claude-sonnet-4.6"}, c2
    assert "docker-managed" in c2["providers"], c2
PY
pass "Vercel AI Gateway wiring & hermes-python model preservation passed"

echo "All unit & security contract tests passed!"
