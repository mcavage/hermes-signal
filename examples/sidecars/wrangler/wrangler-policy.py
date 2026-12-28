#!/usr/bin/env python3
"""Container-enforced read-only policy hook for the isolated `wrangler` sidecar.

All subcommand allowlisting runs first in cli-bridge-server.py. This hook adds
fine-grained argument & SQL enforcement for `wrangler d1 execute` so Hermes can
run read-only SQL queries against remote Cloudflare D1 databases without ever
being able to write, drop, alter, attach, or read local sidecar files.
"""
from __future__ import annotations

import re

_MAX_SQL_LEN = 16384
_DB_NAME_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$")

_D1_EXEC_BOOL_FLAGS = frozenset({"--remote", "--json", "-y", "--yes", "--preview", "-h", "--help"})
_D1_EXEC_VALUE_FLAGS = frozenset({"--command"})

_ALLOWED_LEAD_KEYWORDS = frozenset({"SELECT", "WITH", "VALUES", "EXPLAIN", "PRAGMA"})
_ALLOWED_EXPLAIN_TARGETS = frozenset({"SELECT", "WITH", "VALUES"})
_ALLOWED_READONLY_PRAGMAS = frozenset({
    "TABLE_INFO",
    "TABLE_XINFO",
    "TABLE_LIST",
    "INDEX_LIST",
    "INDEX_INFO",
    "INDEX_XINFO",
    "FOREIGN_KEY_LIST",
    "DATABASE_LIST",
    "COLLATION_LIST",
})

# Any mutating, DDL, transaction, attachment, or extension keyword anywhere
# outside string literals / quoted identifiers is unconditionally blocked.
_FORBIDDEN_SQL_WORDS = frozenset({
    "INSERT",
    "UPDATE",
    "DELETE",
    "UPSERT",
    "DROP",
    "ALTER",
    "CREATE",
    "ATTACH",
    "DETACH",
    "VACUUM",
    "REINDEX",
    "BEGIN",
    "COMMIT",
    "ROLLBACK",
    "SAVEPOINT",
    "RELEASE",
    "ANALYZE",
    "TRIGGER",
    "INTO",
    "LOAD_EXTENSION",
})


def _tokenize_sqlite(sql: str) -> tuple[list[tuple[str, str]], str | None]:
    """Tokenize SQLite SQL while stripping comments and preserving string/ident boundaries.

    Returns (tokens, error_or_None) where each token is (kind, text):
      WORD  - unquoted identifier/keyword (uppercased)
      IDENT - quoted identifier ("...", `...`, [...])
      STRING - string/blob literal ('...', X'...')
      SEMI  - ';'
      PUNCT - single punctuation/operator char
    """
    if "\x00" in sql:
        return [], "SQL must not contain NUL bytes"
    if len(sql) > _MAX_SQL_LEN:
        return [], f"SQL exceeds maximum length of {_MAX_SQL_LEN} characters"

    tokens: list[tuple[str, str]] = []
    i = 0
    n = len(sql)
    while i < n:
        ch = sql[i]

        # Whitespace
        if ch.isspace():
            i += 1
            continue

        # Line comment: -- ... \n
        if ch == "-" and i + 1 < n and sql[i + 1] == "-":
            nl = sql.find("\n", i + 2)
            i = n if nl == -1 else nl + 1
            continue

        # Block comment: /* ... */
        if ch == "/" and i + 1 < n and sql[i + 1] == "*":
            end = sql.find("*/", i + 2)
            if end == -1:
                return [], "unterminated SQL block comment"
            i = end + 2
            continue

        # Blob literal: X'...' or x'...'
        if ch in ("x", "X") and i + 1 < n and sql[i + 1] == "'":
            i += 2
            while i < n:
                if sql[i] == "'":
                    if i + 1 < n and sql[i + 1] == "'":
                        i += 2
                        continue
                    i += 1
                    break
                i += 1
            else:
                return [], "unterminated SQL blob literal"
            tokens.append(("STRING", "X''"))
            continue

        # Single-quoted string literal
        if ch == "'":
            i += 1
            while i < n:
                if sql[i] == "'":
                    if i + 1 < n and sql[i + 1] == "'":
                        i += 2
                        continue
                    i += 1
                    break
                i += 1
            else:
                return [], "unterminated SQL string literal"
            tokens.append(("STRING", "''"))
            continue

        # Double-quoted or backtick-quoted identifier
        if ch in ('"', "`"):
            quote = ch
            i += 1
            while i < n:
                if sql[i] == quote:
                    if i + 1 < n and sql[i + 1] == quote:
                        i += 2
                        continue
                    i += 1
                    break
                i += 1
            else:
                return [], "unterminated SQL quoted identifier"
            tokens.append(("IDENT", quote + quote))
            continue

        # Bracket-quoted identifier: [...]
        if ch == "[":
            end = sql.find("]", i + 1)
            if end == -1:
                return [], "unterminated SQL bracket identifier"
            i = end + 1
            tokens.append(("IDENT", "[]"))
            continue

        # Semicolon
        if ch == ";":
            tokens.append(("SEMI", ";"))
            i += 1
            continue

        # Unquoted word (keyword or identifier)
        if ch.isalpha() or ch == "_":
            j = i + 1
            while j < n and (sql[j].isalnum() or sql[j] == "_"):
                j += 1
            tokens.append(("WORD", sql[i:j].upper()))
            i = j
            continue

        # Numeric literal
        if ch.isdigit():
            j = i + 1
            while j < n and (sql[j].isalnum() or sql[j] == "."):
                j += 1
            tokens.append(("NUM", sql[i:j]))
            i = j
            continue

        # Punctuation / operator
        tokens.append(("PUNCT", ch))
        i += 1

    return tokens, None


def validate_readonly_sql(sql: str) -> str | None:
    """Return an error message if `sql` is not a single read-only SQLite query, else None."""
    tokens, err = _tokenize_sqlite(sql)
    if err:
        return err
    if not tokens:
        return "SQL query must not be empty"

    # Reject any semicolon except an optional single trailing semicolon.
    semi_indices = [idx for idx, (kind, _) in enumerate(tokens) if kind == "SEMI"]
    if semi_indices:
        if len(semi_indices) > 1 or semi_indices[0] != len(tokens) - 1:
            return "multiple SQL statements are not allowed over the read-only bridge"
        tokens = tokens[:-1]
        if not tokens:
            return "SQL query must not be empty"

    first_kind, first_val = tokens[0]
    if first_kind != "WORD" or first_val not in _ALLOWED_LEAD_KEYWORDS:
        return f"only read-only SQL ({', '.join(sorted(_ALLOWED_LEAD_KEYWORDS))}) is allowed; got {first_val!r}"

    # Scan every unquoted keyword in the query for mutating/DDL/dangerous ops.
    for kind, val in tokens:
        if kind == "WORD" and val in _FORBIDDEN_SQL_WORDS:
            return f"SQL keyword '{val}' is not allowed over the read-only bridge"

    # Special-case PRAGMA: strictly schema-inspection pragmas with no assignment (`=`).
    if first_val == "PRAGMA":
        if any(kind == "PUNCT" and val == "=" for kind, val in tokens):
            return "PRAGMA assignment is not allowed over the read-only bridge"
        if len(tokens) < 2 or tokens[1][0] != "WORD" or tokens[1][1] not in _ALLOWED_READONLY_PRAGMAS:
            pname = tokens[1][1] if len(tokens) >= 2 else "<none>"
            return f"PRAGMA '{pname}' is not in the read-only PRAGMA allowlist"
        return None

    # Special-case EXPLAIN [QUERY PLAN] <SELECT|WITH|VALUES> ...
    if first_val == "EXPLAIN":
        idx = 1
        if (
            idx + 1 < len(tokens)
            and tokens[idx] == ("WORD", "QUERY")
            and tokens[idx + 1] == ("WORD", "PLAN")
        ):
            idx += 2
        if idx >= len(tokens) or tokens[idx][0] != "WORD" or tokens[idx][1] not in _ALLOWED_EXPLAIN_TARGETS:
            return "EXPLAIN is only allowed on SELECT, WITH, or VALUES queries"
        return None

    return None


def _check_d1_execute(argv: list[str]) -> str | None:
    """Validate `wrangler d1 execute <db> --remote --command <readonly-sql> [--json]`."""
    rest = argv[2:]
    if not rest:
        return "d1 execute requires <database> --remote --command <SELECT ...>"

    # Allow `wrangler d1 execute --help` cleanly.
    if rest == ["--help"] or rest == ["-h"]:
        return None

    has_remote = False
    sql_cmd: str | None = None
    positionals: list[str] = []

    i = 0
    while i < len(rest):
        tok = rest[i]
        if tok == "--":
            return "unexpected '--' in d1 execute arguments"
        if tok.startswith("-"):
            if "=" in tok:
                flag, val = tok.split("=", 1)
                low = flag.lower()
                if low not in _D1_EXEC_VALUE_FLAGS:
                    return f"flag '{flag}' is not allowed on read-only d1 execute"
                if sql_cmd is not None:
                    return "only one --command flag is allowed on d1 execute"
                sql_cmd = val
                i += 1
                continue
            low = tok.lower()
            if low in _D1_EXEC_BOOL_FLAGS:
                if low == "--remote":
                    has_remote = True
                i += 1
                continue
            if low in _D1_EXEC_VALUE_FLAGS:
                if i + 1 >= len(rest):
                    return f"flag '{tok}' requires a SQL query argument"
                if sql_cmd is not None:
                    return "only one --command flag is allowed on d1 execute"
                sql_cmd = rest[i + 1]
                i += 2
                continue
            return f"flag '{tok}' is not allowed on read-only d1 execute"
        positionals.append(tok)
        i += 1

    if len(positionals) != 1 or not _DB_NAME_RE.fullmatch(positionals[0]):
        return "d1 execute requires a single valid database name or UUID"
    if not has_remote:
        return "d1 execute requires --remote (local/file execution is disabled)"
    if sql_cmd is None:
        return "d1 execute requires --command '<SELECT ...>' (--file is disabled)"

    return validate_readonly_sql(sql_cmd)


def pre_exec(argv: list[str]) -> str | None:
    if len(argv) >= 2 and argv[0].lower() == "d1" and argv[1].lower() == "execute":
        return _check_d1_execute(argv)
    return None
