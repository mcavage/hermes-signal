#!/usr/bin/env python3
"""Container-enforced policy hook for the isolated `gog` (Google Workspace) sidecar.

Enforces three invariants inside hs-gog (unreachable from hs-hermes):
  1. Read-only everywhere across Gmail, Calendar, Drive, Docs, Sheets, Slides,
     Contacts, and Tasks (strict command-prefix allowlist; no send/reply/draft,
     no calendar mutations, no drive upload/delete/move/copy, no auth/config).
  2. Google Docs create + update ONLY on documents created by this agent:
     - `gog docs create <title>` is allowed (without `--parent` so created docs
       cannot inherit sharing from a shared folder, and without `--file` so
       sidecar files cannot be read into Drive). On exit 0, the returned Doc ID
       is persisted atomically to `/data/.owned-docs.json` (uid 1002, mode 0600).
     - `gog docs write|update|insert|edit|find-replace|sed|format|clear|delete|...`
       are allowed ONLY when the target `<docId>` is recorded in
       `/data/.owned-docs.json`.
  3. No sharing, ever: all sharing, ACL/permission mutation, folder inheritance,
     email send/forward, and file-chip/person-chip commands are blocked.
  4. Sidecar filesystem isolation: `--file -` (stdin pipe) is permitted on
     agent-owned `docs write` / `docs update`; all other local file/path flags
     and any argument referencing `/data`, `/etc`, or `/proc` are rejected.
"""
from __future__ import annotations

import json
import os
import re
import threading
from pathlib import Path

_STATE_LOCK = threading.Lock()
_DOC_ID_RE = re.compile(r"^[A-Za-z0-9_-]{10,128}$")

# Strictly read-only commands across Google Workspace (exact leading tokens).
READ_ONLY_PREFIXES: tuple[tuple[str, ...], ...] = (
    # Gmail (read-only)
    ("gmail", "search"),
    ("gmail", "find"),
    ("gmail", "query"),
    ("gmail", "ls"),
    ("gmail", "list"),
    ("gmail", "get"),
    ("gmail", "info"),
    ("gmail", "show"),
    ("gmail", "raw"),
    ("gmail", "url"),
    ("gmail", "history"),
    ("gmail", "messages", "search"),
    ("gmail", "messages", "list"),
    ("gmail", "messages", "ls"),
    ("gmail", "thread", "get"),
    ("gmail", "thread", "info"),
    ("gmail", "thread", "show"),
    ("gmail", "thread", "ids"),
    ("gmail", "thread", "attachments"),
    ("gmail", "labels", "list"),
    ("gmail", "labels", "ls"),
    ("gmail", "labels", "get"),
    # Calendar (read-only)
    ("calendar", "calendars"),
    ("calendar", "events"),
    ("calendar", "list"),
    ("calendar", "ls"),
    ("calendar", "event"),
    ("calendar", "get"),
    ("calendar", "info"),
    ("calendar", "show"),
    ("calendar", "search"),
    ("calendar", "find"),
    ("calendar", "query"),
    ("calendar", "freebusy"),
    ("calendar", "conflicts"),
    ("calendar", "changed"),
    ("calendar", "colors"),
    ("calendar", "labels"),
    ("calendar", "time"),
    ("calendar", "raw"),
    ("calendar", "acl"),
    # Drive (read-only metadata & search; no download/upload/share/delete)
    ("drive", "ls"),
    ("drive", "search"),
    ("drive", "tree"),
    ("drive", "du"),
    ("drive", "get"),
    ("drive", "url"),
    ("drive", "drives"),
    ("drive", "permissions"),
    ("drive", "audit"),
    ("drive", "revisions"),
    ("drive", "raw"),
    # Docs (read-only on any doc)
    ("docs", "info"),
    ("docs", "get"),
    ("docs", "show"),
    ("docs", "cat"),
    ("docs", "text"),
    ("docs", "read"),
    ("docs", "list-tabs"),
    ("docs", "tabs", "list"),
    ("docs", "tabs", "ls"),
    ("docs", "structure"),
    ("docs", "struct"),
    ("docs", "tables"),
    ("docs", "images"),
    ("docs", "headings"),
    ("docs", "paragraphs"),
    ("docs", "list-dropdowns"),
    ("docs", "find-range"),
    ("docs", "raw"),
    # Sheets (read-only)
    ("sheets", "get"),
    ("sheets", "read"),
    ("sheets", "show"),
    ("sheets", "metadata"),
    ("sheets", "info"),
    ("sheets", "read-format"),
    ("sheets", "notes"),
    ("sheets", "raw"),
    # Slides (read-only)
    ("slides", "info"),
    ("slides", "get"),
    ("slides", "show"),
    ("slides", "list-slides"),
    ("slides", "read-slide"),
    ("slides", "locate"),
    ("slides", "raw"),
    # Contacts (read-only)
    ("contacts", "list"),
    ("contacts", "ls"),
    ("contacts", "search"),
    ("contacts", "get"),
    ("contacts", "info"),
    ("contacts", "show"),
    ("contacts", "raw"),
    # Tasks (read-only)
    ("tasks", "lists"),
    ("tasks", "list"),
    ("tasks", "ls"),
    ("tasks", "get"),
    ("tasks", "info"),
    ("tasks", "show"),
    ("tasks", "raw"),
)

# Docs creation prefixes (must not inherit sharing via --parent or read local files).
DOCS_CREATE_PREFIXES: tuple[tuple[str, ...], ...] = (
    ("docs", "create"),
    ("docs", "add"),
    ("docs", "new"),
)

# Docs content-mutation prefixes permitted ONLY on agent-created docIds.
# Note: docId MUST be the immediate positional argument after the subcommand.
DOCS_MUTATE_PREFIXES: tuple[tuple[str, ...], ...] = (
    ("docs", "write"),
    ("docs", "update"),
    ("docs", "insert"),
    ("docs", "edit"),
    ("docs", "find-replace"),
    ("docs", "sed"),
    ("docs", "format"),
    ("docs", "clear"),
    ("docs", "delete"),
    ("docs", "insert-table"),
    ("docs", "cell-update"),
    ("docs", "update-cell"),
    ("docs", "cell-style"),
    ("docs", "table-row"),
    ("docs", "table-column"),
    ("docs", "table-merge"),
    ("docs", "table-unmerge"),
    ("docs", "table-split"),
    ("docs", "table-column-width"),
    ("docs", "insert-page-break"),
    ("docs", "page-break"),
    ("docs", "insert-horizontal-rule"),
    ("docs", "insert-hr"),
    ("docs", "page-layout"),
    ("docs", "set-page-layout"),
    ("docs", "page-setup"),
    ("docs", "add-tab"),
    ("docs", "rename-tab"),
    ("docs", "delete-tab"),
)

# Subcommands that support `--file -` (stdin pipe only).
_STDIN_FILE_ALLOWED: frozenset[tuple[str, ...]] = frozenset({
    ("docs", "write"),
    ("docs", "update"),
})

# Flags that must never be passed from hs-hermes (local I/O, sharing inheritance,
# credential/config overrides, batch state, or dry-run spoofing).
_ALWAYS_FORBIDDEN_FLAGS: frozenset[str] = frozenset({
    "--parent",
    "--parents",
    "--out",
    "-o",
    "--output",
    "--dir",
    "--out-dir",
    "--config",
    "-c",
    "--credentials",
    "--client-secret",
    "--keyring-backend",
    "--keyring-password",
    "--batch",
    "--dry-run",
    "-n",
    "--share",
    "--copy",
    "--upload",
    "--download",
    "--body-file",
    "--content-file",
    "--markdown-file",
    "--input",
    "--input-file",
    "--from-file",
})


def _owned_docs_path() -> Path:
    explicit = os.environ.get("GOG_OWNED_DOCS_FILE", "").strip()
    if explicit:
        return Path(explicit)
    home = os.environ.get("GOG_HOME", "/data").strip() or "/data"
    return Path(home) / ".owned-docs.json"


def _load_owned_docs() -> set[str]:
    p = _owned_docs_path()
    if not p.is_file():
        return set()
    try:
        raw = json.loads(p.read_text(encoding="utf-8"))
        docs = raw.get("docs") if isinstance(raw, dict) else None
        if isinstance(docs, list):
            return {d for d in docs if isinstance(d, str) and _DOC_ID_RE.match(d)}
    except Exception:
        pass
    return set()


def _record_owned_doc(doc_id: str) -> None:
    if not _DOC_ID_RE.match(doc_id):
        return
    p = _owned_docs_path()
    with _STATE_LOCK:
        owned = _load_owned_docs()
        if doc_id in owned:
            return
        owned.add(doc_id)
        p.parent.mkdir(parents=True, exist_ok=True)
        tmp = p.with_name(f".owned-docs.tmp.{os.getpid()}")
        data = json.dumps({"docs": sorted(owned)}, indent=2) + "\n"
        fd = os.open(str(tmp), os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
        try:
            os.write(fd, data.encode("utf-8"))
            os.fsync(fd)
        finally:
            os.close(fd)
        os.replace(tmp, p)


def _match_prefix(argv_low: list[str], prefixes: tuple[tuple[str, ...], ...]) -> tuple[str, ...] | None:
    # Longest match first so ("gmail", "messages", "search") wins over shorter prefixes.
    for pref in sorted(prefixes, key=len, reverse=True):
        if len(argv_low) >= len(pref) and argv_low[: len(pref)] == list(pref):
            return pref
    return None


def _check_flags(argv: list[str], allow_stdin_file: bool) -> str | None:
    i = 0
    n = len(argv)
    while i < n:
        tok = argv[i]
        if tok == "--":
            # Still reject sensitive paths after `--`.
            for rest in argv[i + 1 :]:
                if any(s in rest for s in ("/data/", "/data", "/etc/", "/proc/")):
                    if rest == "/data" or rest.startswith(("/data/", "/etc/", "/proc/")):
                        return "sidecar filesystem paths are not allowed"
            break
        low = tok.lower()
        if tok == "/data" or tok.startswith(("/data/", "/etc/", "/proc/")):
            return "sidecar filesystem paths are not allowed"
        # Check `--file` / `-f` specially: allow ONLY `--file -` / `--file=-` on stdin-capable docs write/update.
        if low in ("--file", "-f") or low.startswith(("--file=", "-f=")) or (len(low) > 2 and low.startswith("-f") and not low.startswith("--")):
            if not allow_stdin_file:
                return "flag '--file' is disabled over the gog bridge (use `docs write <id> --file -` with stdin)"
            if low in ("--file", "-f"):
                if i + 1 >= n or argv[i + 1] != "-":
                    return "only '--file -' (stdin) is permitted; local file paths are blocked"
                i += 2
                continue
            if low in ("--file=-", "-f=-", "-f-"):
                i += 1
                continue
            return "only '--file -' (stdin) is permitted; local file paths are blocked"
        for bad in _ALWAYS_FORBIDDEN_FLAGS:
            if low == bad or low.startswith(bad + "="):
                return f"flag '{bad}' is disabled by gog container policy"
            if len(bad) == 2 and bad.startswith("-") and low.startswith(bad) and not low.startswith("--"):
                return f"flag '{bad}' is disabled by gog container policy"
        i += 1
    return None


def pre_exec(argv: list[str]) -> str | None:
    if not argv:
        return "command required"
    # Never allow leading flags before the service/subcommand.
    if argv[0].startswith("-"):
        return "leading flags before subcommand are not allowed"

    argv_low = [a.lower() for a in argv]

    # 1. Read-only commands
    ro = _match_prefix(argv_low, READ_ONLY_PREFIXES)
    if ro is not None:
        return _check_flags(argv[len(ro) :], allow_stdin_file=False)

    # 2. Docs creation (private in My Drive root; no --parent inheritance, no --file)
    cr = _match_prefix(argv_low, DOCS_CREATE_PREFIXES)
    if cr is not None:
        if len(argv) <= len(cr) or argv[len(cr)].startswith("-"):
            return "docs create requires a title immediately after `docs create`"
        return _check_flags(argv[len(cr) :], allow_stdin_file=False)

    # 3. Docs mutation (ONLY on docIds previously created by this agent)
    mut = _match_prefix(argv_low, DOCS_MUTATE_PREFIXES)
    if mut is not None:
        if len(argv) <= len(mut) or argv[len(mut)].startswith("-"):
            return f"{' '.join(mut)} requires <docId> immediately after the subcommand"
        doc_id = argv[len(mut)].strip()
        if not _DOC_ID_RE.match(doc_id):
            return f"invalid Google Doc ID: {doc_id!r}"
        err = _check_flags(argv[len(mut) + 1 :], allow_stdin_file=(mut in _STDIN_FILE_ALLOWED))
        if err:
            return err
        with _STATE_LOCK:
            owned = _load_owned_docs()
        if doc_id not in owned:
            return (
                f"doc '{doc_id}' was not created by this agent; "
                "updates are only allowed on agent-created Google Docs"
            )
        return None

    lead = " ".join(argv_low[:3])
    return f"command '{lead}' is blocked by gog read-only + agent-owned-docs policy"


def _extract_created_doc_id(stdout_text: str) -> str:
    txt = stdout_text.strip()
    if not txt:
        return ""
    # JSON format (`gog docs create ... --json`): {"file": {"id": "..."}} or {"id": "..."}
    if txt.startswith("{"):
        try:
            obj = json.loads(txt)
            if isinstance(obj, dict):
                cand = obj.get("id") or obj.get("documentId")
                if not cand and isinstance(obj.get("file"), dict):
                    cand = obj["file"].get("id")
                if isinstance(cand, str) and _DOC_ID_RE.match(cand.strip()):
                    return cand.strip()
        except Exception:
            pass
    # Plain text TSV format: `id\t<docId>`
    for line in txt.splitlines():
        parts = line.split("\t", 1)
        if len(parts) == 2 and parts[0].strip().lower() == "id":
            cand = parts[1].strip()
            if _DOC_ID_RE.match(cand):
                return cand
    return ""


def post_exec(argv: list[str], rc: int, stdout: bytes, stderr: bytes) -> None:
    if rc != 0 or not argv:
        return
    argv_low = [a.lower() for a in argv]
    if _match_prefix(argv_low, DOCS_CREATE_PREFIXES) is None:
        return
    doc_id = _extract_created_doc_id(stdout.decode("utf-8", errors="ignore"))
    if doc_id:
        _record_owned_doc(doc_id)
