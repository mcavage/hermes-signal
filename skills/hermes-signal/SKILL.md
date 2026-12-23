---
name: hermes-signal
description: Install, configure, link Signal, set up unattended root-VM rotation, and operate a 24/7 Hermes Agent + Signal Docker Sandbox (`mcavage/hermes-signal`). Use when a user asks to install, deploy, update, rotate, back up, or troubleshoot `hermes-signal` in Docker Sandboxes (local or cloud).
---

# hermes-signal

Deploy and operate [`mcavage/hermes-signal`](https://github.com/mcavage/hermes-signal) — an always-on Hermes Agent you can text on Signal, running in a Docker Sandbox with isolated Docker Hardened Images containers (`hs-hermes` on DHI Python 3.14, `hs-signal` on DHI Java 25, optional `hs-browser` on DHI Debian 13 Chromium) and Docker AI Models (`docker/inference`, zero personal provider keys in the sandbox).

## Prerequisites

1. Verify `sbx` is installed and signed in (`sbx --version` and `sbx --cloud ls` for cloud).
2. If not installed, direct the user to `https://docs.docker.com/sandboxes-cli/install/` and `sbx login`.

## 1. Install / Deploy a 24/7 Cloud Sandbox

Use `scripts/setup-cloud.sh` (from a local checkout or via `curl` from `mcavage/hermes-signal`). By default it creates the `hermes-data` persistent cloud volume, launches `hermes-signal` (`type=included`, `ttl=none`, `browser=true`, `signalMode=note-to-self`, `autoUpdateTime=00:30`, `autoUpdateTz=America/Los_Angeles`), and configures the nightly root-VM rotator schedule 30 minutes later (`01:00 PT`). Pass `--no-rotator` to skip the rotator schedule.

```bash
# Default 24/7 cloud deployment + nightly root-VM rotator
curl -fsSL https://raw.githubusercontent.com/mcavage/hermes-signal/main/scripts/setup-cloud.sh | bash

# Example with overrides (leaner without browser, custom update time, external skills repo)
curl -fsSL https://raw.githubusercontent.com/mcavage/hermes-signal/main/scripts/setup-cloud.sh | bash -s -- \
  --name hermes-signal \
  --no-browser \
  --update-time 02:00 \
  --update-tz America/New_York \
  --skills-repo https://github.com/<user>/skills
```

- Pass `--dry-run` first if the user wants to preview the exact `sbx` commands.
- If create fails with `included_grant_unavailable`, the account (or the organization `sbx` uses) has no included sandbox. `--type micro` is the same size but **billed**, so ask the user first.
- Extra egress hosts: pass `--allow-network HOST` (repeatable) at create. Some organizations don't accept a sandbox's own rules later.
- For a **local** sandbox instead of cloud: `sbx run --name hermes mcavage/hermes-signal:latest`.
- Note: on Cloud, `sbx` prints `warning: kit storage at /home/agent/.hermes is not provisioned for cloud sandboxes` — this is expected; Signal keys and compact Hermes state live on the `-v hermes-data:/var/lib/hermes-signal` cloud volume.

## 2. Nightly Root-VM Rotation (included in `setup-cloud.sh`, or standalone)

Container images (`hs-hermes`, `hs-signal`, `hs-browser`) already auto-upgrade in place daily at `autoUpdateTime` (default `00:30 PT`). The rotator schedule rotates the root `sbx/shell` VM hands-free when a new DHI base publishes — running in a separate locked-down `shell` sandbox so Docker Cloud credentials never enter the Hermes sandbox.

**Credential safety rules:**
- NEVER commit, log, or echo `DOCKER_PAT`.
- Recommend creating a PAT at `https://app.docker.com/settings/personal-access-tokens` with **Read-only** (repo) + **Allow Cloud Sandboxes access (`sandbox:use`)** (auto-generated Docker Desktop CLI tokens lack `sandbox:use`).
- Ask the user to run `setup-cloud.sh` / `setup-rotator.sh` interactively (they auto-detect the Docker username, prompt securely from `/dev/tty` up front before provisioning, and clean up their `0600` temp env file on exit) OR provide `DOCKER_PAT` via their own environment.

```bash
# Add or update just the rotator schedule later:
curl -fsSL https://raw.githubusercontent.com/mcavage/hermes-signal/main/scripts/setup-rotator.sh | bash
```

- Find the schedule ID: `sbx --cloud schedule ls`
- Test the schedule immediately: `sbx --cloud schedule run <schedule-id>`
- Check run history: `sbx --cloud schedule runs <schedule-id>`

## 3. Link Signal & Verify Health

Linking Signal requires the user to scan a QR code from their phone (Signal → Settings → Linked devices → Link new device), so give the user the exact interactive command to run:

```bash
sbx --cloud exec -it hermes-signal hermes-signal link +15551234567
```

After linking, verify everything end-to-end:

```bash
sbx --cloud exec hermes-signal hermes-signal doctor
```

- In the default `note-to-self` mode, `hs-signal` drops all non-Note-to-Self chats/contacts/groups before Hermes ever sees them, and `SIGNAL_ALLOWED_USERS` defaults to the linked number.
- For a dedicated bot number, deploy with `--signal-mode all` and configure `hermes-signal allow +1...,+1...`.

## 4. Connect MCP Servers (Optional)

`hermes-signal` automatically wires Docker Sandboxes' `MCP_GATEWAY_URL` into `~/.hermes/config.yaml` (`mcp_servers.mcp-gateway`) and disables Nous Portal's hosted `connections` toolset (`agent.disabled_toolsets: [connections]`) so MCP traffic stays inside Docker Sandboxes' trust boundary. Ask the user if they want external MCP tools (e.g., Cloudflare, Notion, Linear) and pick the right path:

1. **Predefined Docker Cloud catalog server (CLI + rotator friendly):**
   - Pass `--static-mcp <catalog-id>` (e.g. `notion-remote`) to `scripts/setup-cloud.sh` / `scripts/setup-rotator.sh` (or `sbx --cloud mcp load <catalog-id> --sandbox hermes-signal` if the sandbox already has a gateway).
   - *Warning:* Verify the catalog entry isn't using a deprecated `/sse` URL (as of Dec 2026, Docker's hosted `cloudflare-*` catalog entries still point to Cloudflare's retired `/sse` endpoints returning HTTP 410).
2. **Custom remote OAuth MCP server (e.g. Cloudflare's unified `https://mcp.cloudflare.com/mcp`):**
   - `sbx --cloud` CLI (`--static-mcp` / `mcp load`) currently **only** resolves hosted catalog IDs and rejects custom URLs.
   - Walk the user through the **Docker Cloud Sandboxes Web Console**:
     1. Open **MCP → Add a server → Remote MCP URL** (e.g. `https://mcp.cloudflare.com/mcp`) and complete OAuth.
     2. Open **New → add a public kit → `mcavage/hermes-signal:latest`**, select the connected MCP server under **Tools**, attach the `hermes-data` volume if available, and click **Run**.
   - Note: pause the CLI rotator schedule (`sbx --cloud schedule update <id> --enabled=false`) if the sandbox relies on a Console-UI-only custom MCP server so a nightly CLI recreate doesn't drop it.
3. **Custom remote MCP with proxy-injected bearer token (100% CLI + rotator friendly, zero secrets in `hs-hermes`):**
   - Have the user store a scoped API token in Docker Cloud Secrets bound to the exact MCP host (`sbx --cloud secret set-custom --name <name> --host mcp.cloudflare.com --header Authorization --format 'Bearer %s' --placeholder cf-proxy-managed --value-stdin`), pass `--allow-network mcp.cloudflare.com:443`, and configure `mcp_servers.<name>` in `~/.hermes/config.yaml` with `Authorization: Bearer cf-proxy-managed`.
4. **Local sandbox:** `sbx mcp add <name> --url <url>` supports custom Streamable HTTP URLs and OAuth natively on the CLI, then launch with `sbx run --static-mcp <name> mcavage/hermes-signal:latest`.

Verify after connecting: `sbx --cloud exec hermes-signal docker exec hs-hermes hermes mcp test <server-name>`.

## 5. Day-2 Operations

| Task | Command (replace `hermes-signal` with sandbox name) |
|---|---|
| Health & lockdown check | `sbx --cloud exec hermes-signal hermes-signal doctor` |
| Status & pending root-VM notice | `sbx --cloud exec hermes-signal hermes-signal status` |
| Check/apply container image updates now | `sbx --cloud exec hermes-signal hermes-signal update` |
| Force-pull & recreate containers | `sbx --cloud exec hermes-signal hermes-signal upgrade` |
| Flush Hermes state to cloud volume | `sbx --cloud exec hermes-signal hermes-signal save` |
| Portable backup (Hermes state + Signal keys) | `sbx --cloud exec hermes-signal hermes-signal backup /tmp/backup.tar.gz && sbx --cloud cp hermes-signal:/tmp/backup.tar.gz ./backup.tar.gz` |
| Logs | `sbx --cloud exec hermes-signal hermes-signal logs [gateway\|signal\|browser\|autoupdate\|bootstrap]` |
| Safe manual recreate (preserves cloud volume) | `sbx --cloud exec hermes-signal hermes-signal save && sbx --cloud stop hermes-signal` (wait until stopped) `&& sbx --cloud rm --force hermes-signal` then re-run `setup-cloud.sh` |
