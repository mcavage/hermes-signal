#!/usr/bin/env python3
"""Check and bump checksum-pinned upstream dependencies in this repository.

Dependabot covers GitHub Actions, while .github/workflows/publish.yml resolves
sbx/shell, DHI base image digests, and NousResearch/hermes-agent daily. This
script covers the remaining pinned artifacts that require paired checksums or
OCI tag lookups:

  - base/Dockerfile.signal: AsamK/signal-cli + matching exquo/signal-libs-build arm64 libsignal
  - base/Dockerfile.lightpanda: lightpanda-io/browser (amd64 + arm64)
  - examples/sidecars/gog/Dockerfile: openclaw/gogcli (amd64 + arm64)
  - kit-set/hermes-signal-with-inference.yaml: docker.io/docker/inference semver tag

Exits non-zero if any upstream check fails (never masks partial failure as up-to-date).

Usage:
  scripts/bump-deps.py [--dry-run] [--summary FILE]
"""
from __future__ import annotations

import argparse
import hashlib
import json
import os
import re
import sys
import tarfile
import tempfile
import urllib.error
import urllib.parse
import urllib.request
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent


def _semver_tuple(v: str) -> tuple[int, ...] | None:
    parts = v.lstrip("v").split(".")
    if not parts or not all(p.isdigit() for p in parts):
        return None
    return tuple(int(p) for p in parts)


def _is_newer(candidate: str, current: str) -> bool:
    c_t, cur_t = _semver_tuple(candidate), _semver_tuple(current)
    if c_t is not None and cur_t is not None:
        return c_t > cur_t
    return candidate != current


def _http_open(url: str, *, accept: str | None = None, timeout: int = 60):
    headers = {"User-Agent": "hermes-signal-bump-deps/1.0"}
    if accept:
        headers["Accept"] = accept
    tok = os.environ.get("GH_TOKEN") or os.environ.get("GITHUB_TOKEN")
    host = (urllib.parse.urlparse(url).hostname or "").lower()
    if tok and host == "api.github.com":
        headers["Authorization"] = f"Bearer {tok}"
    req = urllib.request.Request(url, headers=headers)
    return urllib.request.urlopen(req, timeout=timeout)


def _http_get(url: str, *, accept: str | None = None) -> bytes:
    with _http_open(url, accept=accept) as resp:
        return resp.read()


def _download_and_hash(url: str, dest: Path | None = None) -> str:
    h = hashlib.sha256()
    with _http_open(url, timeout=180) as resp:
        if dest is not None:
            with open(dest, "wb") as out:
                while chunk := resp.read(1024 * 1024):
                    h.update(chunk)
                    out.write(chunk)
        else:
            while chunk := resp.read(1024 * 1024):
                h.update(chunk)
    return h.hexdigest()


def _gh_latest_release(repo: str) -> dict:
    raw = _http_get(
        f"https://api.github.com/repos/{repo}/releases/latest",
        accept="application/vnd.github+json",
    )
    return json.loads(raw.decode("utf-8"))


def _asset_sha256(assets: list[dict], name: str) -> str | None:
    for a in assets:
        if a.get("name") == name:
            dig = (a.get("digest") or "").strip()
            if dig.startswith("sha256:") and len(dig) == 71:
                return dig[7:]
            url = a.get("browser_download_url")
            if url:
                return _download_and_hash(url)
    return None


def _get_arg(text: str, name: str) -> str:
    m = re.search(rf"^ARG {re.escape(name)}=([^\s]+)$", text, re.M)
    return m.group(1) if m else ""


def _set_arg(text: str, name: str, val: str) -> str:
    new, n = re.subn(rf"^(ARG {re.escape(name)}=)[^\s]+$", rf"\g<1>{val}", text, count=1, flags=re.M)
    if n != 1:
        raise RuntimeError(f"could not update ARG {name}")
    return new


def bump_signal(dry_run: bool) -> str | None:
    path = ROOT / "base/Dockerfile.signal"
    text = path.read_text()
    cur_sig = _get_arg(text, "SIGNAL_CLI_VERSION")
    cur_lib = _get_arg(text, "LIBSIGNAL_VERSION")

    rel = _gh_latest_release("AsamK/signal-cli")
    new_sig = rel["tag_name"].lstrip("v")
    if not _is_newer(new_sig, cur_sig):
        return None

    asset_name = f"signal-cli-{new_sig}.tar.gz"
    asset = next((a for a in rel.get("assets", []) if a.get("name") == asset_name), None)
    if not asset:
        print(f"signal-cli {new_sig}: asset {asset_name} not found yet; skipping", file=sys.stderr)
        return None

    with tempfile.TemporaryDirectory() as td:
        tgz = Path(td) / asset_name
        sig_sha = _download_and_hash(asset["browser_download_url"], tgz)

        lib_ver = ""
        with tarfile.open(tgz, "r:gz") as tf:
            for member in tf.getnames():
                m = re.search(r"/lib/libsignal-client-([0-9][0-9A-Za-z._-]*)\.jar$", member)
                if m:
                    lib_ver = m.group(1)
                    break
        if not lib_ver:
            raise RuntimeError(f"signal-cli {new_sig}: could not find libsignal-client-*.jar")

    if lib_ver == cur_lib:
        lib_sha = _get_arg(text, "LIBSIGNAL_ARM64_SHA256")
    else:
        lib_url = (
            f"https://github.com/exquo/signal-libs-build/releases/download/"
            f"libsignal_v{lib_ver}/libsignal_jni.so-v{lib_ver}-aarch64-unknown-linux-gnu.tar.gz"
        )
        try:
            lib_sha = _download_and_hash(lib_url)
        except urllib.error.HTTPError as exc:
            if exc.code == 404:
                print(
                    f"signal-cli {new_sig} needs libsignal {lib_ver}, arm64 build not published yet (404); skipping",
                    file=sys.stderr,
                )
                return None
            raise

    updated = _set_arg(text, "SIGNAL_CLI_VERSION", new_sig)
    updated = _set_arg(updated, "SIGNAL_CLI_SHA256", sig_sha)
    updated = _set_arg(updated, "LIBSIGNAL_VERSION", lib_ver)
    updated = _set_arg(updated, "LIBSIGNAL_ARM64_SHA256", lib_sha)
    if not dry_run:
        path.write_text(updated)
    lib_note = f", libsignal `{cur_lib}` -> `{lib_ver}`" if lib_ver != cur_lib else ""
    return f"- `signal-cli`: `{cur_sig}` -> `{new_sig}`{lib_note} (`base/Dockerfile.signal`)"


def bump_lightpanda(dry_run: bool) -> str | None:
    path = ROOT / "base/Dockerfile.lightpanda"
    text = path.read_text()
    cur = _get_arg(text, "LIGHTPANDA_VERSION")

    rel = _gh_latest_release("lightpanda-io/browser")
    new = rel["tag_name"].lstrip("v")
    if not _is_newer(new, cur):
        return None

    assets = rel.get("assets", [])
    amd64_sha = _asset_sha256(assets, "lightpanda-x86_64-linux")
    arm64_sha = _asset_sha256(assets, "lightpanda-aarch64-linux")
    if not amd64_sha or not arm64_sha:
        print(f"lightpanda {new}: linux amd64/arm64 assets not ready; skipping", file=sys.stderr)
        return None

    updated = _set_arg(text, "LIGHTPANDA_VERSION", new)
    updated = _set_arg(updated, "LIGHTPANDA_AMD64_SHA256", amd64_sha)
    updated = _set_arg(updated, "LIGHTPANDA_ARM64_SHA256", arm64_sha)
    if not dry_run:
        path.write_text(updated)
    return f"- `lightpanda`: `{cur}` -> `{new}` (`base/Dockerfile.lightpanda`)"


def bump_gog(dry_run: bool) -> str | None:
    path = ROOT / "examples/sidecars/gog/Dockerfile"
    text = path.read_text()
    cur = _get_arg(text, "GOG_VERSION")

    rel = _gh_latest_release("openclaw/gogcli")
    new = rel["tag_name"].lstrip("v")
    if not _is_newer(new, cur):
        return None

    assets = rel.get("assets", [])
    amd64_sha = _asset_sha256(assets, f"gogcli_{new}_linux_amd64.tar.gz")
    arm64_sha = _asset_sha256(assets, f"gogcli_{new}_linux_arm64.tar.gz")
    if not amd64_sha or not arm64_sha:
        print(f"gogcli {new}: linux amd64/arm64 assets not ready; skipping", file=sys.stderr)
        return None

    updated = _set_arg(text, "GOG_VERSION", new)
    updated = _set_arg(updated, "GOG_AMD64_SHA256", amd64_sha)
    updated = _set_arg(updated, "GOG_ARM64_SHA256", arm64_sha)
    if not dry_run:
        path.write_text(updated)
    return f"- `gogcli` (example sidecar): `{cur}` -> `{new}` (`examples/sidecars/gog/Dockerfile`)"


def bump_wrangler(dry_run: bool) -> str | None:
    path = ROOT / "examples/sidecars/wrangler/Dockerfile"
    if not path.is_file():
        return None
    text = path.read_text()
    cur = _get_arg(text, "WRANGLER_VERSION")
    if not cur:
        return None
    data = json.loads(_http_get("https://registry.npmjs.org/wrangler/latest").decode("utf-8"))
    new = (data.get("version") or "").strip()
    if not new or not _is_newer(new, cur):
        return None
    updated = _set_arg(text, "WRANGLER_VERSION", new)
    if not dry_run:
        path.write_text(updated)
    return f"- `wrangler` (example sidecar): `{cur}` -> `{new}` (`examples/sidecars/wrangler/Dockerfile`)"


def bump_docker_inference(dry_run: bool) -> str | None:
    path = ROOT / "kit-set/hermes-signal-with-inference.yaml"
    text = path.read_text()
    m = re.search(r"docker\.io/docker/inference:([0-9]+\.[0-9]+\.[0-9]+)", text)
    if not m:
        return None
    cur = m.group(1)
    cur_tuple = tuple(int(x) for x in cur.split("."))

    versions = []
    next_url: str | None = "https://hub.docker.com/v2/repositories/docker/inference/tags?page_size=100"
    for _ in range(20):
        if not next_url:
            break
        data = json.loads(_http_get(next_url).decode("utf-8"))
        for item in data.get("results", []):
            name = item.get("name", "")
            sm = re.fullmatch(r"([0-9]+)\.([0-9]+)\.([0-9]+)", name)
            if sm:
                versions.append((tuple(int(x) for x in sm.groups()), name))
        next_url = data.get("next")
    if not versions:
        raise RuntimeError("no semver tags found for docker/inference")
    versions.sort()
    latest_tuple, latest = versions[-1]
    if latest_tuple <= cur_tuple:
        return None

    updated = text.replace(f"docker.io/docker/inference:{cur}", f"docker.io/docker/inference:{latest}", 1)
    if not dry_run:
        path.write_text(updated)
        for script_rel in ("kit-set/hermes-signal-full.yaml", "scripts/setup-cloud.sh", "scripts/rotate-cloud-sandbox.sh"):
            sp = ROOT / script_rel
            if sp.is_file():
                st = sp.read_text()
                if f"docker.io/docker/inference:{cur}" in st:
                    sp.write_text(st.replace(f"docker.io/docker/inference:{cur}", f"docker.io/docker/inference:{latest}"))
    return f"- `docker/inference`: `{cur}` -> `{latest}` (`kit-set/hermes-signal-with-inference.yaml`)"


def bump_sbx(dry_run: bool) -> str | None:
    path = ROOT / "scripts/rotate-cloud-sandbox.sh"
    text = path.read_text()
    m = re.search(r'^SBX_VERSION="\$\{SBX_VERSION:-(v[^}]+)\}"$', text, re.M)
    if not m:
        return None
    cur = m.group(1)

    rel = _gh_latest_release("docker/sbx-releases")
    new = rel["tag_name"]
    if not _is_newer(new, cur):
        return None

    assets = rel.get("assets", [])
    amd64_sha = _asset_sha256(assets, "DockerSandboxes-linux-amd64.tar.gz")
    arm64_sha = _asset_sha256(assets, "DockerSandboxes-linux-arm64.tar.gz")
    if not amd64_sha or not arm64_sha:
        print(f"sbx {new}: linux amd64/arm64 assets not ready; skipping", file=sys.stderr)
        return None

    updated = re.sub(
        r'^(SBX_VERSION="\$\{SBX_VERSION:-)v[^}]+(\}")$',
        rf"\g<1>{new}\g<2>",
        text, count=1, flags=re.M,
    )
    updated = re.sub(r'^(SBX_AMD64_SHA256=")[^"]+(")$', rf"\g<1>{amd64_sha}\g<2>", updated, count=1, flags=re.M)
    updated = re.sub(r'^(SBX_ARM64_SHA256=")[^"]+(")$', rf"\g<1>{arm64_sha}\g<2>", updated, count=1, flags=re.M)
    if not dry_run:
        path.write_text(updated)
    return f"- `sbx` CLI (rotator): `{cur}` -> `{new}` (`scripts/rotate-cloud-sandbox.sh`)"


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--dry-run", action="store_true", help="Report available bumps without modifying files")
    ap.add_argument("--summary", help="Write Markdown bullet list of changes to this path")
    args = ap.parse_args()

    changes: list[str] = []
    errors: list[str] = []
    for fn in (bump_signal, bump_lightpanda, bump_gog, bump_wrangler, bump_sbx, bump_docker_inference):
        try:
            note = fn(args.dry_run)
            if note:
                changes.append(note)
        except Exception as exc:
            msg = f"{fn.__name__}: {exc}"
            print(f"error: {msg}", file=sys.stderr)
            errors.append(msg)

    if changes:
        body = "\n".join(changes) + "\n"
        print(body, end="")
        if args.summary:
            Path(args.summary).write_text(body)
    elif not errors:
        print("All pinned dependencies are up to date.")
        if args.summary:
            Path(args.summary).write_text("")
    else:
        if args.summary:
            Path(args.summary).write_text("")

    return 1 if errors else 0


if __name__ == "__main__":
    raise SystemExit(main())
