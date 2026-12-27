![Hermes Agent](https://raw.githubusercontent.com/NousResearch/hermes-agent/main/assets/banner.png)

# hermes-signal workload image

[![Docker Sandboxes](https://img.shields.io/badge/Docker_Sandboxes-workload_image-2496ED?style=for-the-badge&logo=docker&logoColor=white)](https://docs.docker.com/ai/sandboxes/customize/)
[![Docker Hardened Images](https://img.shields.io/badge/Docker_Hardened_Images-free_%26_open_source-2496ED?style=for-the-badge&logo=docker&logoColor=white)](https://www.docker.com/products/hardened-images/)
[![Hermes Agent](https://img.shields.io/badge/Hermes_Agent-thin_admin_plane-FFD700?style=for-the-badge)](https://hermes-agent.nousresearch.com/)
[![License: MIT](https://img.shields.io/badge/License-MIT-green?style=for-the-badge)](https://github.com/mcavage/hermes-signal/blob/main/LICENSE)

![amd64 | arm64](https://img.shields.io/badge/platforms-linux%2Famd64_%7C_linux%2Farm64-555)
![Docker Pulls](https://img.shields.io/docker/pulls/mcavage/hermes-signal-base)

> **This is the image layer under the [`mcavage/hermes-signal`](https://hub.docker.com/r/mcavage/hermes-signal) sandbox kit. You probably want that one.**
> Docker Sandboxes' web console limits a kit's own layers to 64 MiB and requires a public base image, so the heavy parts live here and the kit is just the descriptor.

## What's inside

- **`docker.io/sbx/shell`**, Docker's sandbox template built on [Docker Hardened Images](https://www.docker.com/products/hardened-images/) (Debian 13; DHI is free and open source under Apache 2.0), pinned by digest at build time: `agent` user, bash, git, Docker engine, CA store.
- A **thin admin plane (<5 MB)**: `qrencode`, `python3-yaml` (for `docker/inference`), and the kit's scripts in `/opt/hermes-signal/bin` (`hermes`, `hermes-containers`, `hermes-signal`, `hermes-autoupdate`).

The agent doesn't run here (and no multi-GB Hermes seed is shipped here): Hermes (DHI Python 3.14), signal-cli (DHI Java 25) and optional Chromium (DHI Debian 13) each run in their own container from [`mcavage/hermes-signal-runtime`](https://hub.docker.com/r/mcavage/hermes-signal-runtime).

## Tags

| Tag | |
|---|---|
| `latest` | Newest build |
| `YYYYMMDD` | Build date |
| `fp-<hash>` | Content fingerprint: Hermes release + base digests + repo files |
| `ci-<hash>-amd64`, `ci-<hash>-arm64` | Per-architecture images behind the multi-arch tags |

Images carry labels with the source commit and the Hermes release they were tested against (`io.github.mcavage.hermes-signal.tested-hermes`). Checked daily by [GitHub Actions](https://github.com/mcavage/hermes-signal/actions/workflows/publish.yml) for `sbx/shell` and DHI security updates, and only published after a smoke test on both architectures.

**[Source on GitHub →](https://github.com/mcavage/hermes-signal)**

*An independent project. Not affiliated with or endorsed by Nous Research, Signal Messenger or Docker. Hermes Agent banner © Nous Research (MIT).*
