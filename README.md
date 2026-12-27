# hermes-signal

[![Docker Sandboxes kit v3](https://img.shields.io/badge/Docker_Sandboxes-sbx%2B-2496ED?style=flat-square&logo=docker&logoColor=white)](https://docs.docker.com/ai/sandboxes/)
[![Docker Hardened Images](https://img.shields.io/badge/Docker_Hardened_Images-dhi.io-2496ED?style=flat-square&logo=docker&logoColor=white)](https://www.docker.com/products/hardened-images/)
[![publish](https://github.com/mcavage/hermes-signal/actions/workflows/publish.yml/badge.svg)](https://github.com/mcavage/hermes-signal/actions/workflows/publish.yml)
[![License: MIT](https://img.shields.io/badge/License-MIT-green?style=flat-square)](LICENSE)

**Text yourself on Signal. [Hermes Agent](https://hermes-agent.nousresearch.com/) texts back, even with your laptop shut.**

Open **Note to Self** on your phone: *"Check the latest Hermes release, summarize what changed, and set a schedule to brief me every morning."* Your agent runs 24/7 in a hardened cloud microVM with a real terminal, on-demand Chromium, memories, cron, and skills. Up and running in a couple minutes.

## Why this beats a DIY VPS

Running an always-on agent (Hermes, OpenClaw, whatever) usually means a sleeping laptop or a hand-rolled VPS where one prompt-injected page can read your `.env`, dump your chats, and call anywhere on the internet. This stack locks every layer down by default:

- **Signal Note-to-Self firewall ([`signal-proxy`](base/bin/signal-proxy)).** No second phone number needed. Link as a secondary device, and `signal-proxy` drops every other DM, group, contact, and attachment in memory before Hermes ever sees a byte (flip `signalMode=all` for a dedicated bot number).
- **MicroVM + enforced egress allowlist ([`kit/hermes-signal.yaml`](kit/hermes-signal.yaml)).** Runs inside a Docker Sandbox microVM whose host proxy allows only explicit domains (GitHub, PyPI, `*.signal.org`, Docker Hub, model endpoints). Direct internet and external DNS forwarding from every container are blocked.
- **Three read-only containers on [Docker Hardened Images](https://www.docker.com/products/hardened-images/).** Hermes (`dhi.io/python:3.14` + pinned SQLite 3.53.4 WAL), `signal-cli` (`dhi.io/eclipse-temurin:25`), and on-demand Chromium (`dhi.io/debian-base:trixie`, its own renderer sandbox **ON**) run non-root with `--read-only`, `--cap-drop ALL`, `no-new-privileges`, and no Docker socket. Hermes's binaries are immutable; Signal keys live in a container Hermes cannot see.
- **Zero API keys on disk.** Uses Docker AI Models (`docker/inference`) by default, or bring your own frontier keys via `sbx secret set`. The host proxy injects auth on egress, so nothing sits in `.env` for a prompt injection to steal. Telemetry is off.
- **Self-updating against CVEs.** Daily CI rebuilds and smoke-tests amd64 + arm64 on fresh DHI bases. Containers roll nightly at `00:30 PT`; an optional separate `shell` schedule rotates the root VM at `01:00 PT` only when the root `sbx/shell` VM layer actually changes, using a least-privilege `sandbox:use` token that never touches the Hermes sandbox.
- **Runs on sbx+ Included.** [Docker lists sbx+ at $20/month](https://www.docker.com/pricing/#agents) (limited-time), including an always-on 2 GB cloud sandbox and $30/month in model credits. Idles at ~730 MB RAM with ~70% free disk (use `browser=lightpanda` or `browser=false` to keep extra RAM headroom).

## Get started

Prerequisites: Signal on your phone, the [`sbx` CLI](https://docs.docker.com/sandboxes-cli/install/) (0.45.0+), and an sbx+ account (`sbx login`). Up and running in ~2 minutes.

**Option 1: Run the setup script.** It preflights your login, creates the persistent volume, boots `hermes-signal`, waits for fresh DHI containers, runs all 26 `doctor` checks, and offers to configure the nightly root-VM rotator:

```bash
curl -fsSL https://raw.githubusercontent.com/mcavage/hermes-signal/main/scripts/setup-cloud.sh | bash
```

**Option 2: Hand it to your agent.** Point Claude Code, Codex, OpenCode, or Hermes at `github.com/mcavage/hermes-signal` ([`skills/hermes-signal/SKILL.md`](skills/hermes-signal/SKILL.md)) and ask it to install and configure `hermes-signal`.

**Link your phone** (scan the terminal QR in **Signal → Settings → Linked devices → Link new device**), then open **Note to Self** and text Hermes:

```bash
sbx --cloud exec -it hermes-signal hermes-signal link +15551234567
```

<details>
<summary>Prefer raw commands, local run, Web Console, or custom flags?</summary>

**Manual cloud commands:**

```bash
sbx login
sbx --cloud volume create hermes-data
sbx --cloud run --detach --type included --ttl none --name hermes-signal \
  -v hermes-data:/var/lib/hermes-signal mcavage/hermes-signal:latest
sbx --cloud exec -it hermes-signal hermes-signal link +15551234567
sbx --cloud exec hermes-signal hermes-signal doctor
```

- **Local sandbox:** `sbx run --name hermes-signal mcavage/hermes-signal:latest`
- **Web Console:** **New → Add a public kit →** `mcavage/hermes-signal:latest`
- **Preview or customize `setup-cloud.sh`:** pass `--dry-run`, `--type micro` (billed; for accounts without an included sandbox), `--static-mcp <catalog-id>` (attach predefined Docker Cloud MCP catalog servers, e.g. `notion-remote`), `--allow-network HOST`, `--browser chromium|lightpanda|false`, `--no-rotator`, `--signal-mode all`, `--update-time 02:00`, `--update-tz America/New_York`, or `--skills-repo https://github.com/<you>/skills` after `bash -s --`.

</details>

## Extending Hermes

- **Docker Sandboxes MCP servers:** `hermes-signal` automatically forwards `MCP_GATEWAY_URL` into `hs-hermes`, wires `mcp_servers.mcp-gateway` in `~/.hermes/config.yaml`, and disables Nous Portal's hosted `connections` toolset by default so MCP calls stay on Docker's gateway.
  - **Predefined cloud catalog servers** (`notion-remote`, etc.): pass `--static-mcp <catalog-id>` (repeatable) to `setup-cloud.sh` or `sbx --cloud run`.
  - **Custom OAuth remote MCP servers** (e.g. Cloudflare's unified `https://mcp.cloudflare.com/mcp`): add the URL in **Docker Cloud Console → MCP → Add a server**, then launch `mcavage/hermes-signal:latest` from the Console UI with that server selected under **Tools** (`sbx --cloud` CLI only resolves hosted catalog IDs today).
  - **Custom remote MCP via CLI + nightly rotator (zero secrets in `hs-hermes`):** store a scoped token with `sbx --cloud secret set-custom --host <host> --header Authorization --format 'Bearer %s' --placeholder <sentinel> --value-stdin` and pass `--allow-network <host>:443`.
  - **Local sandbox:** `sbx mcp add <name> --url <url>` (OAuth supported natively), then `sbx run --static-mcp <name> mcavage/hermes-signal:latest`.
- **Isolated CLI / service sidecars (`gog`, `wrangler`, `o365`, etc.):** compose an `sbx` mixin kit that drops `/etc/hermes-signal/sidecars.d/<name>.conf` (see [`docs/sidecars.md`](docs/sidecars.md), [`examples/sidecars/gog/`](examples/sidecars/gog/), and [`examples/sidecars/wrangler/`](examples/sidecars/wrangler/)).

## Honest boundaries

Container isolation stops a prompt-injected agent from reading your Signal keys, modifying Hermes's binaries, bypassing the egress proxy, or accessing Docker Cloud credentials. It does **not** stop a compromised agent from texting your Note-to-Self thread while running, editing its own `~/.hermes/config.yaml`, or reading cookies in the throwaway Chromium session (keep it logged out of sensitive accounts). Revoke the linked device anytime from your phone. Full threat model in [`docs/security.md`](docs/security.md).

## Docs

[Architecture & Hardening](docs/architecture.md) · [Operations & Configuration](docs/operations.md) · [Mixin Sidecars](docs/sidecars.md) · [Security Model](docs/security.md) · [Verification & Testing](TESTING.md) · [Agent Skill](skills/hermes-signal/SKILL.md) · [MIT License](LICENSE)
