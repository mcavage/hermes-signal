# Operations & Configuration

## Cloud persistence (24/7 sandboxes)

On Cloud, kit `volume@1` storage isn't provisioned (`kit storage … is not provisioned` is expected), so `~/.hermes` lives on the sandbox's 9.9 GB root disk across stop/resume.

To keep your Signal link and Hermes user state (~3.5 MB: skills, memories, cron, scripts, `config.yaml`, `.env`, SQLite DBs) across sandbox deletes and recreates, attach one 89 MB managed cloud volume at `/var/lib/hermes-signal`:

```bash
curl -fsSL https://raw.githubusercontent.com/mcavage/hermes-signal/main/scripts/setup-cloud.sh | bash
```

What the volume stores:
- `/var/lib/hermes-signal/signal-cli/` — Signal identity keys (uid `1001`, bind-mounted only into `hs-signal`).
- `/var/lib/hermes-signal/hermes-state.tar.gz` — compact Hermes user-state archive (`~/.hermes`), auto-saved every 15 minutes (with a previous-generation `.prev` fallback) and after daily maintenance, auto-restored on recreate by `hermes-bootstrap`.
- `/var/lib/hermes-signal/hermes-workspace.tar.gz` — compact `~/workspace` archive (excludes `node_modules`, `.venv`, build caches; saved automatically whenever >= 20 MB headroom remains on the cloud volume), auto-restored on recreate by `hermes-bootstrap`.

If either archive can't be restored, it is kept as `<archive>.unrestored` (when headroom permits) instead of being overwritten by the next save.

Cloud volumes snapshot **on sandbox exit**, so always stop cleanly before removing a sandbox:

```bash
sbx --cloud exec hermes-signal hermes-signal save --strict
sbx --cloud stop hermes-signal     # wait until status is stopped
sbx --cloud rm --force hermes-signal
```

## Kit arguments

Pass with `--kit-arg hermes-signal.<name>=<value>` (or via `scripts/setup-cloud.sh` flags):

| Argument | Default | Description |
|---|---|---|
| `autoUpdate` | `true` | Check daily for newer DHI container images (`hermes`, `signal`, `browser`), auto-upgrade containers in place, and record pending root `sbx/shell` updates for `status`/`doctor` |
| `autoUpdateTime` | `00:30` | Daily 24h `HH:MM` time in `autoUpdateTz` for in-place container updates (default `00:30` so an optional `01:00` root-VM rotator never collides) |
| `autoUpdateTz` | `America/Los_Angeles` | IANA timezone for `autoUpdateTime` |
| `timezone` | `America/Los_Angeles` | IANA timezone (`TZ`) for Hermes, cron jobs, and container clocks |
| `notifyRootUpdate` | `false` | Send a Signal message when a newer root `sbx/shell` image is available (off by default; `status`/`doctor` still show it) |
| `browser` | `true` | Browser container mode: `true`/`chromium` (default, Chromium Headless Shell with real screenshots), `lightpanda` (~20 MB RAM, text-first DOM/JS, no pixel screenshots), or `false` (disabled) |
| `signalMode` | `note-to-self` | `note-to-self` drops all non-Note-to-Self chats/contacts/groups inside `hs-signal` before Hermes ever sees them; set `all` for a dedicated bot number |
| `skillsRepo` | empty | Git URL of an [agentskills.io](https://agentskills.io) skills repo mounted via `skills.external_dirs` and fast-forwarded on each start if clean |
| `skillsRef` | empty | Branch or tag of `skillsRepo` (empty = default branch) |

## Daily self-updates & unattended root-VM rotation

| Layer | How it updates | Default schedule |
|---|---|---|
| **Containers** (`hs-hermes`, `hs-signal`, `hs-browser`) | `hermes-autoupdate` checks Docker Hub manifest digests through the proxy, saves state, and runs `hermes-containers upgrade` automatically | Daily at `00:30 PT` (`autoUpdateTime` / `autoUpdateTz`) |
| **Root VM** (`sbx/shell` DHI base) | `publish.yml` only republishes the root kit digest when `sbx/shell`, `base/`, `kit/`, or `kit-set/` change; `scripts/setup-rotator.sh` automates recreate via a separate locked-down `sbx --cloud schedule` | Daily at `01:00 PT` (30 min after container updates) |

`scripts/setup-cloud.sh` configures both the 24/7 sandbox and the nightly root-VM rotator schedule by default (pass `--no-rotator` to skip). Create a Docker PAT at `https://app.docker.com/settings/personal-access-tokens` with **Read-only** (repo) + **Allow Cloud Sandboxes access (`sandbox:use`)** so the rotator can rotate your sandbox and pull images without write access to your Docker Hub repositories. To configure or update just the rotator schedule later:

```bash
curl -fsSL https://raw.githubusercontent.com/mcavage/hermes-signal/main/scripts/setup-rotator.sh | bash
```

Options for `setup-rotator.sh`: `--name`, `--volume`, `--type`, `--ttl`, `--kit`, `--time HH:MM`, `--timezone TZ`, `--kit-arg KEY=VAL`, `--allow-network HOST`, `--script-ref <sha>`, `--dry-run`.

## Day-2 commands

Run from the sandbox admin shell (`sbx exec -it <name> bash` or `sbx --cloud exec <name> ...`):

| Task | Command |
|---|---|
| Link Signal (QR) | `hermes-signal link +15551234567 [device-name]` |
| Configure allowlist | `hermes-signal allow +15551234567,+15557654321` |
| End-to-end health + lockdown check | `hermes-signal doctor` |
| Service status + pending root notice | `hermes-signal status` |
| Check & apply image updates now | `hermes-signal update` |
| Force-pull & recreate containers | `hermes-signal upgrade` |
| Flush Hermes state to cloud volume | `hermes-signal save` |
| Portable backup / restore | `hermes-signal backup [out.tar.gz]` · `hermes-signal restore <archive.tar.gz>` |
| Logs | `hermes-signal logs gateway\|signal\|browser\|bootstrap\|autoupdate\|<sidecar>` |
| Restart | `hermes gateway restart` · `hermes-signal restart signal\|browser\|gateway\|autoupdate\|<sidecar>\|all` |
| Mixin sidecars | `hermes-signal sidecar list\|exec` (see [`docs/sidecars.md`](sidecars.md)) |
| Forget local Signal link | `hermes-signal reset` |
| Container shell / debug | `hermes-containers status \| logs <role> \| shell <role> \| check` |

## Models & keys

Models come from **Docker AI Models** via the bundled `docker/inference` mixin (`provider: custom:docker-managed`, billed to your `sbx login` account through the host credential proxy). Zero provider API keys live inside the sandbox.

### Vercel AI Gateway / Token Pass (proxy-injected, zero keys on disk)

`ai-gateway.vercel.sh:443` and `AI_GATEWAY_API_KEY` are pre-wired in the kit's network policy and proxy-placeholder allowlist. Store your Vercel AI Gateway key as a Docker Cloud custom secret:

```bash
printf '%s' "$VERCEL_AI_GATEWAY_KEY" | sbx --cloud secret set-custom \
  --name vercel-ai-gw \
  --host ai-gateway.vercel.sh \
  --env AI_GATEWAY_API_KEY \
  --value-stdin
```

Then recreate (or rotate) the sandbox so the proxy injects the `sbx-cs-*` placeholder into `hs-hermes`, and switch the default with one command (or interactively via `hermes model` / `/model` on Signal):

```bash
sbx --cloud exec hermes-signal hermes-signal model vercel                       # default: deepseek/deepseek-v4.1-flash-1214
sbx --cloud exec hermes-signal hermes-signal model vercel anthropic/claude-sonnet-4.6
sbx --cloud exec hermes-signal hermes-signal model docker                       # switch back to Docker AI Models
```

Your selected `model` provider is preserved across reboots and nightly rotations while `providers.docker-managed` remains available as a fallback.

To switch models or use a different provider, run `hermes model` inside the container (any key you enter is stored in `~/.hermes/.env`; add any extra provider hosts to the network policy). Hermes's first-run telemetry prompt is answered **off** automatically (`hermes setup telemetry` changes it).

## Skills

`skillsRepo` mounts an [agentskills.io](https://agentskills.io) repo (`SKILL.md` layout) via Hermes's `skills.external_dirs`. `hermes-skills-sync` clones it to `~/.hermes/external-skills/` and fast-forwards on start only when the checkout is clean (if Hermes patched an external skill in place, sync pauses and tells you to inspect `git diff`). Skills Hermes creates itself live in `~/.hermes/skills/`.
