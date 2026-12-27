# hermes-signal container images

[![Docker Hardened Images](https://img.shields.io/badge/Docker_Hardened_Images-free_%26_open_source-2496ED?style=for-the-badge&logo=docker&logoColor=white)](https://www.docker.com/products/hardened-images/)
[![License: MIT](https://img.shields.io/badge/License-MIT-green?style=for-the-badge)](https://github.com/mcavage/hermes-signal/blob/main/LICENSE)
![amd64 | arm64](https://img.shields.io/badge/platforms-linux%2Famd64_%7C_linux%2Farm64-555)

> **These are the runtime containers inside the [`mcavage/hermes-signal`](https://hub.docker.com/r/mcavage/hermes-signal) sandbox kit. You don't run them directly.** The kit's sandbox pulls them (pinned by digest) into its own Docker engine and starts them read-only, with no capabilities, as non-root, firewalled to the sandbox proxy.

| Tag | Base | Contains | Runs as |
|---|---|---|---|
| `hermes` | `dhi.io/python:3.14-debian13-dev` | Hermes Agent packaged read-only in `/opt/hermes-agent/.venv` (with `pm-runtime` + pinned SQLite 3.53.4 WAL), supervisor, bash, git, curl, jq, ripgrep, and the kit's scripts. User state lives in `~/.hermes`. | uid 1000 |
| `signal` | `dhi.io/eclipse-temurin:25-jdk-dev` | signal-cli 0.14 (checksum-pinned, stripped amd64 + arm64 libsignal) + `signal-proxy` Note-to-Self firewall. Nothing else. | uid 1001 |
| `browser` | `dhi.io/debian-base:trixie-dev` | Native multi-arch Debian 13 `chromium-headless-shell` + NSS proxy CA trust + on-demand CDP forwarder (Chromium's own sandbox on, zero Hermes files). Default (`browser=chromium`). | uid 1000 |
| `lightpanda` | `dhi.io/debian-base:trixie-dev` | Checksum-pinned Lightpanda headless browser (~20 MB RAM, telemetry off, behind caller-IP-gated `cdp-forward`). Opt-in via `browser=lightpanda`. | uid 1000 |
| `wrangler` | `dhi.io/node:24-debian13-dev` | Isolated read-only Cloudflare Wrangler CLI sidecar (`examples/sidecars/wrangler/`), behind bearer-authenticated `cli-bridge-server`. | uid 1003 |

Each image is built `FROM` a [Docker Hardened Images](https://www.docker.com/products/hardened-images/) base pinned by digest, and `apt` prefers Docker's hardened system packages (`+dhi` builds), falling back to Debian where needed (for example `chromium-headless-shell`). signal-cli, the aarch64 libsignal library, SQLite 3.53.4, and Lightpanda are checksum-pinned downloads.

Tags: `hermes`, `signal`, `browser`, `lightpanda`, `wrangler` (newest), plus `<role>-YYYYMMDD` and `<role>-fp-<hash>`. Checked daily by [GitHub Actions](https://github.com/mcavage/hermes-signal/actions/workflows/publish.yml) for security updates and new Hermes releases, and smoke-tested on amd64 and arm64 before publishing.

**[Source on GitHub →](https://github.com/mcavage/hermes-signal)**

*An independent project. Not affiliated with or endorsed by Nous Research, Signal Messenger or Docker.*
