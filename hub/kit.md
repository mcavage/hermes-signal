![Hermes Agent](https://raw.githubusercontent.com/NousResearch/hermes-agent/main/assets/banner.png)

# Hermes Agent + Signal, as a Docker Sandboxes kit

[![Docker Sandboxes kit v3](https://img.shields.io/badge/Docker_Sandboxes-kit_v3-2496ED?style=for-the-badge&logo=docker&logoColor=white)](https://docs.docker.com/ai/sandboxes/customize/)
[![Docker Hardened Images](https://img.shields.io/badge/Docker_Hardened_Images-free_%26_open_source-2496ED?style=for-the-badge&logo=docker&logoColor=white)](https://www.docker.com/products/hardened-images/)
[![Signal](https://img.shields.io/badge/Signal-ready-3A76F0?style=for-the-badge&logo=signal&logoColor=white)](https://signal.org)
[![Hermes Agent](https://img.shields.io/badge/Hermes_Agent-Nous_Research-FFD700?style=for-the-badge)](https://hermes-agent.nousresearch.com/)
[![License: MIT](https://img.shields.io/badge/License-MIT-green?style=for-the-badge)](https://github.com/mcavage/hermes-signal/blob/main/LICENSE)

![amd64 | arm64](https://img.shields.io/badge/platforms-linux%2Famd64_%7C_linux%2Farm64-555)
![Docker Pulls](https://img.shields.io/docker/pulls/mcavage/hermes-signal)
[![publish](https://github.com/mcavage/hermes-signal/actions/workflows/publish.yml/badge.svg)](https://github.com/mcavage/hermes-signal/actions/workflows/publish.yml)

An always-on [Hermes Agent](https://hermes-agent.nousresearch.com/) you can text on **Signal**, running in a [Docker Sandbox](https://docs.docker.com/ai/sandboxes/). It uses **Docker AI Models**, so the sandbox holds none of your own provider keys, and Hermes, signal-cli and Chromium each run in their own locked-down container.

## Quick start

```bash
sbx login                                   # Docker AI Models bill to your Docker account
sbx run --name hermes mcavage/hermes-signal:latest
```

Cloud sandbox: `sbx --cloud run mcavage/hermes-signal:latest`. Web console: **New → add a public kit →** `mcavage/hermes-signal:latest`. Fits on the 2 GB **Included** shape (or larger). The first start pulls the container image into the sandbox's Docker engine, so give it a few minutes before the first `hermes` attach.

### Run it 24/7 (sbx+)

```bash
sbx --cloud volume create hermes-data
sbx --cloud run --type included --ttl none --name hermes-signal \
  -v hermes-data:/var/lib/hermes-signal \
  mcavage/hermes-signal:latest
```

`--type included` uses the 2 GB cloud sandbox included with your sbx+ plan and `--ttl none` removes the deadline (your account has to allow that). Mounting one cloud volume at `/var/lib/hermes-signal` persists your Signal keys directly and auto-saves/restores Hermes's compact user state (~3.5 MB) while keeping Signal keys isolated from `hs-hermes` (always `sbx --cloud stop` before deleting so the volume snapshots cleanly; `hermes-signal backup` / `restore` also creates a portable archive).

### Link Signal (once, inside the sandbox)

```bash
sbx --cloud exec -it hermes-signal hermes-signal link +15551234567   # scan QR: Signal → Settings → Linked devices
sbx --cloud exec hermes-signal hermes-signal doctor                   # 26 live lockdown + health checks
```

By default (`signalMode=note-to-self`), a filtering proxy inside `hs-signal` drops every DM, group, contact, and sync event outside your own **Note to Self** thread in memory before Hermes ever sees it, and restricts outbound sends to yourself. For a dedicated bot number, pass `--kit-arg hermes-signal.signalMode=all` and configure `hermes-signal allow +1...,+1...`.

## What you get

| | |
|---|---|
| **Lean & self-updating** | Thin workload image (~1.2 MB on top of `sbx/shell`) for ~12s cloud creates. Hermes is packaged read-only on DHI Python 3.14 (with pinned SQLite 3.53.4 WAL); every day at `00:30 PT` (configurable via `autoUpdateTime` / `autoUpdateTz`) the sandbox checks for newer DHI container images and upgrades them in place. |
| **Isolated by default** | Up to three containers (hermes, signal-cli, optional Chromium): read-only root filesystem, no capabilities, non-root, no Docker socket, external DNS blocked, egress only through the sandbox proxy. Signal keys and Chromium never share a filesystem with the agent. `hermes-signal doctor` proves it from the inside. |
| **No personal keys** | Models come from Docker AI Models via `docker/inference`. Telemetry is answered **off**. |
| **Signal that works** | signal-cli 0.14 on DHI Java 25 (with stripped amd64 + arm64 libsignal builds), allowed through the network policy. |
| **Optional browser tools** | Native Chromium runs on demand in its own container with its own sandbox on and a throwaway profile, shutting down after 60 seconds idle. Pass `browser=lightpanda` or `browser=false` for lower memory. |

## Kit arguments

Pass with `--kit-arg hermes-signal.<name>=<value>`.

| Argument | Default | Meaning |
|---|---|---|
| `autoUpdate` | `true` | Check daily (default `00:30` PT) for newer DHI container images and auto-upgrade containers in place (`false` to opt out) |
| `autoUpdateTime` | `00:30` | Daily time (`HH:MM`, 24h in `autoUpdateTz`) for in-place container updates |
| `autoUpdateTz` | `America/Los_Angeles` | IANA timezone for `autoUpdateTime` |
| `notifyRootUpdate` | `false` | Send a Signal message when a newer root `sbx/shell` image is available (`status`/`doctor` always report it) |
| `browser` | `true` | Browser mode: `true`/`chromium` (default), `lightpanda` (~20 MB RAM), or `false` |
| `signalMode` | `note-to-self` | `note-to-self` drops all non-Note-to-Self messages/contacts/groups inside `hs-signal`; use `all` for a dedicated bot number |
| `skillsRepo` / `skillsRef` | empty | An [agentskills.io](https://agentskills.io) repo mounted into Hermes, fast-forwarded on each start if clean |

## Isolation

- Each container has its own image, built on a Docker Hardened Images base ([`mcavage/hermes-signal-runtime`](https://hub.docker.com/r/mcavage/hermes-signal-runtime)).
- **signal**: owns the keys. **hermes**: the agent (no Docker socket, no root, no capabilities, read-only system files, `noexec` `/tmp`). **browser**: Chromium with its own sandbox on, a throwaway profile, none of Hermes's files.
- Egress is firewalled to the sandbox proxy only and external container DNS forwarding is disabled, so the network policy and credential injection apply to all containers.
- It doesn't hide cookies from Hermes (its `browser_cdp` tool can read them), and a compromised agent can still use the Signal API while the sandbox runs. Details in [`docs/security.md`](https://github.com/mcavage/hermes-signal/blob/main/docs/security.md).

## Tags

| Tag | |
|---|---|
| `latest` | Newest build |
| `YYYYMMDD` | Build date |
| `3.0.0` | Kit version (moves with rebuilds) |
| `fp-<hash>` | Full content fingerprint |
| `root-<hash>` | Root-VM-only fingerprint (moves only when `sbx/shell`, `base/`, `kit/`, or `kit-set/` change) |

A scheduled GitHub Action checks every day (05:23 UTC) for security updates across `sbx/shell`, DHI Python/Debian/Java/Node, and new Hermes releases. It smoke-tests amd64 and arm64 and **doesn't publish if the newest Hermes breaks the kit**.

## What it can reach

GitHub, PyPI, Nous model catalog, Docker AI Models, `*.signal.org`, `skills.sh`, and Docker Hub for the sandbox's own image pulls. Nothing else.

## Security notes

- The agent has a terminal. **Always set an allowlist** (`hermes-signal allow`) or stay in `note-to-self` mode.
- The Signal linked-device credentials live in the signal container's data directory (persisted on your cloud volume if attached, or sandbox-local otherwise), out of the agent's reach. Revoke the sandbox any time from Signal → Settings → Linked devices.
- Message contents are never written to the logs.

## Links

- Source, issues and docs: **[github.com/mcavage/hermes-signal](https://github.com/mcavage/hermes-signal)**
- [`mcavage/hermes-signal-workload`](https://hub.docker.com/r/mcavage/hermes-signal-workload) (the workload kit this set is built from) · [`mcavage/hermes-signal-base`](https://hub.docker.com/r/mcavage/hermes-signal-base) (workload image) · [`mcavage/hermes-signal-runtime`](https://hub.docker.com/r/mcavage/hermes-signal-runtime) (the three container images)
- [Hermes Agent docs](https://hermes-agent.nousresearch.com/docs/) · [Docker Sandboxes kits](https://docs.docker.com/ai/sandboxes/customize/) · [signal-cli](https://github.com/AsamK/signal-cli)

*An independent project. Not affiliated with or endorsed by Nous Research, Signal Messenger or Docker. Hermes Agent banner © Nous Research (MIT).*
