#!/usr/bin/env python3
"""Generic hardened CLI-over-HTTP bridge for hermes-signal sidecar containers.

Runs inside an isolated sidecar container on hs-net (unreachable from the
internet, never shares credentials with hs-hermes). Executes ONE pinned binary
(CLI_BIN) with shell=False, bounded concurrency, bounded streaming output,
process-group timeout cleanup, caller IP & bearer-token checks, and optional
subcommand allow/deny policies.

Environment variables:
  CLI_BIN               Absolute path to the wrapped CLI binary (required)
  CLI_PORT              HTTP listen port (default: 8080)
  CLI_DENY_SUBCOMMANDS  Comma-separated subcommands/prefixes to block (e.g. "auth,logout,deploy")
  CLI_ALLOW_SUBCOMMANDS Optional comma-separated allowlist of leading subcommand prefixes
                        (single words like "whoami" or multi-word prefixes like "deployments list")
  CLI_DENY_FLAGS        Optional comma-separated flags to block (e.g. "-c,--config")
  CLI_ALLOW_CALLER_ENV  Optional comma-separated NAME=REGEX allowlist of non-secret
                        caller env vars permitted in POST /exec {"env": {...}}
                        (e.g. "CLOUDFLARE_ACCOUNT_ID=^[a-fA-F0-9]{32}$")
  CLI_POLICY_HOOK       Optional absolute path to a Python module defining
                        pre_exec(argv) -> str | None and/or
                        post_exec(argv, rc, stdout, stderr) -> None
  CLI_TIMEOUT_SECS      Max seconds per invocation (default: 120)
  CLI_MAX_OUTPUT_BYTES  Max bytes captured for stdout/stderr each (default: 4194304)
  CLI_MAX_CONCURRENT    Max concurrent subprocesses (default: 4)
  HS_ALLOWED_CLIENT_IP  Optional caller IP restriction (e.g. 172.30.0.10 = hs-hermes)
  HS_BRIDGE_TOKEN       Optional bearer token required on POST /exec
"""
import base64
import hmac
import importlib.util
import json
import os
import re
import signal
import socket
import subprocess
import sys
import threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

CLI_BIN = os.environ.get("CLI_BIN", "").strip()
PORT = int(os.environ.get("CLI_PORT", "8080"))
TIMEOUT = max(1, int(os.environ.get("CLI_TIMEOUT_SECS", "120")))
MAX_OUT = max(4096, int(os.environ.get("CLI_MAX_OUTPUT_BYTES", str(4 * 1024 * 1024))))
MAX_CONCURRENT = max(1, int(os.environ.get("CLI_MAX_CONCURRENT", "4")))
DENY_RULES = [
    tuple(tok for tok in entry.strip().lower().split() if tok)
    for entry in os.environ.get("CLI_DENY_SUBCOMMANDS", "").split(",")
    if entry.strip()
]
ALLOW_RULES = [
    tuple(tok for tok in entry.strip().lower().split() if tok)
    for entry in os.environ.get("CLI_ALLOW_SUBCOMMANDS", "").split(",")
    if entry.strip()
]
DENY_FLAGS = {
    f.strip().lower()
    for f in os.environ.get("CLI_DENY_FLAGS", "").split(",")
    if f.strip()
}
ALLOWED_CLIENT_IP = os.environ.get("HS_ALLOWED_CLIENT_IP", "").strip()
BRIDGE_TOKEN = os.environ.get("HS_BRIDGE_TOKEN", "").strip()
POLICY_HOOK_PATH = os.environ.get("CLI_POLICY_HOOK", "").strip()

_FORBIDDEN_CALLER_ENV_EXACT = frozenset({
    "PATH", "HOME", "TMPDIR", "XDG_CONFIG_HOME", "LD_PRELOAD", "LD_LIBRARY_PATH",
    "NODE_OPTIONS", "NODE_EXTRA_CA_CERTS", "NODE_USE_ENV_PROXY",
    "HTTP_PROXY", "HTTPS_PROXY", "NO_PROXY", "http_proxy", "https_proxy", "no_proxy",
    "SSL_CERT_FILE", "REQUESTS_CA_BUNDLE", "CURL_CA_BUNDLE",
    "CLOUDFLARE_API_TOKEN", "GOG_KEYRING_PASSWORD", "GOG_HOME",
})
_FORBIDDEN_CALLER_ENV_PREFIXES = ("PYTHON", "HS_", "CLI_", "WRANGLER_LOG")


def _parse_allow_caller_env(raw: str) -> dict[str, re.Pattern[str]]:
    rules: dict[str, re.Pattern[str]] = {}
    for entry in raw.split(","):
        entry = entry.strip()
        if not entry:
            continue
        if "=" not in entry:
            raise RuntimeError(f"CLI_ALLOW_CALLER_ENV entry must be NAME=REGEX: {entry!r}")
        name, pattern = entry.split("=", 1)
        name = name.strip()
        pattern = pattern.strip()
        if not re.fullmatch(r"[A-Za-z_][A-Za-z0-9_]*", name):
            raise RuntimeError(f"CLI_ALLOW_CALLER_ENV invalid env name: {name!r}")
        if name in _FORBIDDEN_CALLER_ENV_EXACT or name.upper().startswith(_FORBIDDEN_CALLER_ENV_PREFIXES):
            raise RuntimeError(f"CLI_ALLOW_CALLER_ENV forbids overriding sensitive var: {name!r}")
        if not pattern:
            raise RuntimeError(f"CLI_ALLOW_CALLER_ENV requires non-empty regex for {name!r}")
        rules[name] = re.compile(pattern)
    return rules


ALLOW_CALLER_ENV = _parse_allow_caller_env(os.environ.get("CLI_ALLOW_CALLER_ENV", ""))

_exec_sem = threading.BoundedSemaphore(MAX_CONCURRENT)
_policy_hook = None


def _load_policy_hook():
    if not POLICY_HOOK_PATH:
        return None
    if not os.path.isabs(POLICY_HOOK_PATH) or not os.path.isfile(POLICY_HOOK_PATH):
        raise RuntimeError(f"CLI_POLICY_HOOK must be an existing absolute file path: {POLICY_HOOK_PATH!r}")
    spec = importlib.util.spec_from_file_location("hs_cli_policy_hook", POLICY_HOOK_PATH)
    if spec is None or spec.loader is None:
        raise RuntimeError(f"could not load CLI_POLICY_HOOK: {POLICY_HOOK_PATH!r}")
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


def _leading_positionals(argv: list[str], limit: int = 3) -> list[str]:
    """Return the first `limit` non-flag tokens (handles both `--flag sub` and `--flag val sub`)."""
    out: list[str] = []
    for tok in argv:
        if tok == "--" or tok.startswith("-"):
            continue
        out.append(tok.lower())
        if len(out) >= limit:
            break
    return out


def _matches_tuple_anywhere(tokens: list[str], rule: tuple[str, ...]) -> bool:
    n = len(rule)
    if n == 0 or len(tokens) < n:
        return False
    rule_list = list(rule)
    for i in range(len(tokens) - n + 1):
        if tokens[i : i + n] == rule_list:
            return True
    return False


def _check_policy(argv: list[str]) -> str | None:
    if DENY_FLAGS:
        for tok in argv:
            if tok == "--":
                break
            low = tok.lower()
            for flag in DENY_FLAGS:
                # Match `--flag`, `--flag=val`, `-f`, `-f=val`, and attached
                # short-flag forms like `-c/path` or clustered `-xc`.
                if low == flag or low.startswith(flag + "="):
                    return f"flag '{flag}' is disabled over the agent bridge"
                if len(flag) == 2 and flag.startswith("-") and low.startswith(flag) and not low.startswith("--"):
                    return f"flag '{flag}' is disabled over the agent bridge"
    if ALLOW_RULES:
        # Strict leading-prefix match directly on argv (no skipping leading flags)
        # so flag-value pairs cannot smuggle an unapproved subcommand past ALLOW.
        argv_low = [tok.lower() for tok in argv]
        if not any(len(argv_low) >= len(rule) and argv_low[: len(rule)] == list(rule) for rule in ALLOW_RULES):
            lead = " ".join(argv_low[:2]) if argv_low else "<none>"
            return f"subcommand '{lead}' is not in CLI_ALLOW_SUBCOMMANDS"
        # Defense-in-depth deny check on leading non-flag tokens (e.g. blocks
        # denied verbs even if an allowlist rule was overly broad).
        deny_limit = max((len(r) for r in DENY_RULES), default=1) + 1
        pos = _leading_positionals(argv, limit=max(2, deny_limit))
    else:
        # Without ALLOW_RULES, scan leading positionals (up to 3 to preserve
        # backward compat for search terms like `gmail search auth` while
        # catching `--flag val auth`).
        pos = _leading_positionals(argv, limit=2)
    for blocked in DENY_RULES:
        if _matches_tuple_anywhere(pos, blocked):
            label = " ".join(blocked)
            return (
                f"subcommand '{label}' is disabled over the agent bridge "
                "(run it from the sandbox admin shell via `hermes-signal sidecar exec`)"
            )
    return None


def _drain_bounded(stream, limit: int) -> tuple[bytes, bool]:
    """Read a pipe incrementally up to `limit` bytes without buffering unbounded output."""
    buf = bytearray()
    truncated = False
    try:
        while True:
            chunk = stream.read(65536)
            if not chunk:
                break
            if len(buf) < limit:
                take = limit - len(buf)
                buf.extend(chunk[:take])
                if len(chunk) > take:
                    truncated = True
            else:
                truncated = True
    finally:
        try:
            stream.close()
        except Exception:
            pass
    return bytes(buf), truncated


def _validate_caller_env(raw_env) -> tuple[dict[str, str], tuple[int, str] | None]:
    if raw_env is None:
        return {}, None
    if not isinstance(raw_env, dict) or len(raw_env) > 16:
        return {}, (400, "env must be an object with <= 16 entries")
    validated: dict[str, str] = {}
    for k, v in raw_env.items():
        if not isinstance(k, str) or not isinstance(v, str):
            return {}, (400, "env keys and values must be strings")
        pat = ALLOW_CALLER_ENV.get(k)
        if pat is None:
            return {}, (403, f"env var '{k}' is not in CLI_ALLOW_CALLER_ENV")
        if len(v) > 256 or not pat.fullmatch(v):
            return {}, (400, f"env var '{k}' failed validation")
        validated[k] = v
    return validated, None


def _run_bounded(argv: list[str], stdin_bytes: bytes, extra_env: dict[str, str] | None = None) -> tuple[int, bytes, bytes]:
    run_env = None
    if extra_env:
        run_env = os.environ.copy()
        run_env.update(extra_env)
    proc = subprocess.Popen(
        [CLI_BIN, *argv],
        stdin=subprocess.PIPE,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        shell=False,
        start_new_session=True,
        env=run_env,
    )
    out_box: list[tuple[bytes, bool]] = [(b"", False)]
    err_box: list[tuple[bytes, bool]] = [(b"", False)]

    def _read_out():
        out_box[0] = _drain_bounded(proc.stdout, MAX_OUT)

    def _read_err():
        err_box[0] = _drain_bounded(proc.stderr, MAX_OUT)

    def _write_in():
        try:
            if stdin_bytes and proc.stdin is not None:
                proc.stdin.write(stdin_bytes)
        except OSError:
            pass
        finally:
            if proc.stdin is not None:
                try:
                    proc.stdin.close()
                except OSError:
                    pass

    t_in = threading.Thread(target=_write_in, daemon=True)
    t_out = threading.Thread(target=_read_out, daemon=True)
    t_err = threading.Thread(target=_read_err, daemon=True)
    t_in.start()
    t_out.start()
    t_err.start()

    try:
        rc = proc.wait(timeout=TIMEOUT)
    except subprocess.TimeoutExpired:
        try:
            os.killpg(proc.pid, signal.SIGTERM)
        except ProcessLookupError:
            pass
        try:
            proc.wait(timeout=3)
        except subprocess.TimeoutExpired:
            pass
        try:
            os.killpg(proc.pid, signal.SIGKILL)
        except ProcessLookupError:
            pass
        try:
            proc.wait(timeout=2)
        except subprocess.TimeoutExpired:
            pass
        t_out.join(timeout=2)
        t_err.join(timeout=2)
        raise

    # Ensure any stray descendants holding stdout/stderr pipes are cleaned up.
    t_in.join(timeout=2)
    t_out.join(timeout=5)
    t_err.join(timeout=5)
    if t_out.is_alive() or t_err.is_alive():
        try:
            os.killpg(proc.pid, signal.SIGKILL)
        except ProcessLookupError:
            pass
        t_out.join(timeout=2)
        t_err.join(timeout=2)

    stdout, out_trunc = out_box[0]
    stderr, err_trunc = err_box[0]
    if out_trunc:
        stderr += f"\n[cli-bridge: stdout truncated at {MAX_OUT} bytes]\n".encode()
    if err_trunc:
        stderr += f"\n[cli-bridge: stderr truncated at {MAX_OUT} bytes]\n".encode()
    return rc, stdout, stderr


class Handler(BaseHTTPRequestHandler):
    def log_message(self, fmt: str, *args) -> None:
        # Log method, normalized route, and status only — never query strings or user data.
        route = self.path.split("?", 1)[0]
        if route not in ("/healthz", "/exec"):
            route = "/<other>"
        sys.stderr.write(f"cli-bridge: {self.command} {route} -> {args[1] if len(args) > 1 else ''}\n")

    def _send_json(self, code: int, obj: dict) -> None:
        raw = json.dumps(obj).encode("utf-8")
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(raw)))
        self.end_headers()
        self.wfile.write(raw)

    def _check_caller(self, *, require_token: bool) -> bool:
        if ALLOWED_CLIENT_IP and self.client_address[0] not in (ALLOWED_CLIENT_IP, "127.0.0.1"):
            self._send_json(403, {"error": "forbidden caller"})
            return False
        if require_token and BRIDGE_TOKEN:
            auth = (self.headers.get("Authorization") or "").encode("utf-8", errors="ignore")
            expected = f"Bearer {BRIDGE_TOKEN}".encode("utf-8")
            if not hmac.compare_digest(auth, expected):
                self._send_json(401, {"error": "unauthorized"})
                return False
        return True

    def do_GET(self) -> None:
        self.connection.settimeout(15)
        if not self._check_caller(require_token=False):
            return
        if self.path.split("?", 1)[0] == "/healthz":
            self._send_json(200, {"ok": True, "bin": os.path.basename(CLI_BIN)})
            return
        self._send_json(404, {"error": "not found"})

    def do_POST(self) -> None:
        self.connection.settimeout(30)
        if not self._check_caller(require_token=True):
            return
        if self.path.split("?", 1)[0] != "/exec":
            self._send_json(404, {"error": "not found"})
            return
        cl_raw = self.headers.get("Content-Length")
        if cl_raw is None:
            self._send_json(411, {"error": "Content-Length required"})
            return
        try:
            length = int(cl_raw)
        except ValueError:
            self._send_json(400, {"error": "invalid Content-Length"})
            return
        if length < 0 or length > 16 * 1024 * 1024:
            self._send_json(413, {"error": "request too large"})
            return
        # Acquire concurrency slot BEFORE reading/decoding up to 16 MiB.
        if not _exec_sem.acquire(blocking=False):
            self._send_json(503, {"error": "bridge busy (too many concurrent invocations)"})
            return
        try:
            try:
                raw_body = self.rfile.read(length)
                if len(raw_body) != length:
                    self._send_json(400, {"error": "truncated request body"})
                    return
                req = json.loads(raw_body.decode("utf-8"))
                argv = req.get("argv")
                if not isinstance(argv, list) or len(argv) > 512 or not all(isinstance(a, str) for a in argv):
                    self._send_json(400, {"error": "argv must be a list of <= 512 strings"})
                    return
                stdin_b64 = req.get("stdin_b64") or ""
                stdin_bytes = base64.b64decode(stdin_b64, validate=True) if stdin_b64 else b""
                caller_env, env_err = _validate_caller_env(req.get("env"))
            except Exception as exc:
                self._send_json(400, {"error": f"bad request: {exc}"})
                return

            if env_err is not None:
                self._send_json(env_err[0], {"error": env_err[1]})
                return

            denied = _check_policy(argv)
            if not denied and _policy_hook is not None and hasattr(_policy_hook, "pre_exec"):
                denied = _policy_hook.pre_exec(argv)
            if denied:
                self._send_json(403, {"error": denied})
                return

            self.connection.settimeout(TIMEOUT + 15)
            rc, stdout, stderr = _run_bounded(argv, stdin_bytes, caller_env)
            if _policy_hook is not None and hasattr(_policy_hook, "post_exec"):
                try:
                    _policy_hook.post_exec(argv, rc, stdout, stderr)
                except Exception as exc:
                    sys.stderr.write(f"cli-bridge: post_exec hook error: {exc}\n")
            self._send_json(200, {
                "exit_code": rc,
                "stdout_b64": base64.b64encode(stdout).decode("ascii"),
                "stderr_b64": base64.b64encode(stderr).decode("ascii"),
            })
        except subprocess.TimeoutExpired:
            self._send_json(504, {"error": f"command timed out after {TIMEOUT}s"})
        except Exception as exc:
            self._send_json(500, {"error": str(exc)})
        finally:
            _exec_sem.release()


_conn_sem = threading.BoundedSemaphore(max(16, MAX_CONCURRENT * 4))


class ReusableHTTPServer(ThreadingHTTPServer):
    allow_reuse_address = True
    daemon_threads = True

    def server_bind(self):
        self.socket.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        self.socket.bind(self.server_address)
        host, port = self.server_address[:2]
        self.server_name = str(host)
        self.server_port = int(port)

    def process_request(self, request, client_address):
        if not _conn_sem.acquire(blocking=False):
            try:
                request.close()
            except Exception:
                pass
            return
        try:
            super().process_request(request, client_address)
        except Exception:
            _conn_sem.release()
            raise

    def process_request_thread(self, request, client_address):
        try:
            super().process_request_thread(request, client_address)
        finally:
            _conn_sem.release()


def main() -> None:
    global _policy_hook
    if not CLI_BIN or not os.access(CLI_BIN, os.X_OK):
        sys.stderr.write(f"cli-bridge: CLI_BIN is missing or not executable: {CLI_BIN!r}\n")
        raise SystemExit(1)
    try:
        _policy_hook = _load_policy_hook()
    except Exception as exc:
        sys.stderr.write(f"cli-bridge: failed to load policy hook: {exc}\n")
        raise SystemExit(1)
    srv = ReusableHTTPServer(("0.0.0.0", PORT), Handler)

    def _shutdown(_signum, _frame):
        threading.Thread(target=srv.shutdown, daemon=True).start()

    signal.signal(signal.SIGTERM, _shutdown)
    signal.signal(signal.SIGINT, _shutdown)
    sys.stderr.write(f"cli-bridge: serving {CLI_BIN} on :{PORT}\n")
    try:
        srv.serve_forever()
    except KeyboardInterrupt:
        pass
    finally:
        srv.server_close()


if __name__ == "__main__":
    main()
