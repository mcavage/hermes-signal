# Mixin Sidecar Containers

Add extra isolated containers (Google Workspace via `gog`, Microsoft 365, private MCP servers) by composing an **`sbx` mixin kit** with `mcavage/hermes-signal`.

One path, zero ad-hoc host mutations:
- The mixin declares its own `network-policy@1`, `agent-context`, and drops a root-owned `/etc/hermes-signal/sidecars.d/<name>.conf` into the sandbox image.
- Sidecar credentials live on `/var/lib/hermes-signal/sidecars/<name>` (uid-isolated, persisted on the cloud volume, **never mounted in `hs-hermes`**).
- Every sidecar runs read-only, non-root, `--cap-drop ALL`, `no-new-privileges`, egress-firewalled on `hs-net`, restricted to `HS_ALLOWED_CLIENT_IP=172.30.0.10` (`hs-hermes`), and — when using `CLI_SHIM` — authenticated with a per-sandbox random `HS_BRIDGE_TOKEN`.

## `.conf` contract (`/etc/hermes-signal/sidecars.d/<name>.conf`)

Strict `KEY=VALUE` lines (parsed without `eval`/`source`; unknown/duplicate keys, reserved env overrides, root UIDs, and shim collisions are rejected):

```ini
IMAGE=docker.io/you/hermes-sidecar-gog:latest
USER=1002:1002          # Numeric non-root uid:gid (uid 0 refused)
MEMORY=256m             # Cap on >= 3 GB VMs
MEMORY_LOW=128m         # Cap on < 3 GB (Micro/Included) VMs
PIDS_LIMIT=128
TMPFS_SIZE=64m
DATA_MOUNT=/data        # Mounts /var/lib/hermes-signal/sidecars/<name>:/data (mode 0700)
PORT=8080               # Defaults to 8080 when CLI_SHIM is set
HEALTH_PATH=/healthz    # Checked by `hermes-containers check`
AUTO_UPDATE=true
CLI_SHIM=gog            # Repeatable: mounts hs-cli-shim at /usr/local/bin/<cmd>:ro in hs-hermes
ENV=CLI_ALLOW_SUBCOMMANDS=gmail,calendar,drive,docs
HERMES_ENV=KEY=VALUE    # Optional env exported into hs-hermes (e.g. MCP URL)
PASS_ENV=HOST_VAR       # Optional host env var forwarded to the sidecar
```

## Admin commands

```bash
hermes-signal sidecar list
hermes-signal sidecar exec <name> <command...>   # one-time interactive auth inside hs-<name>
hermes-signal logs <name>
hermes-signal restart <name>
```

> **Note for remote MCP servers (Cloudflare, Notion, Linear, etc.):** you don't need a sidecar — `hermes-signal` automatically wires Docker Sandboxes' MCP gateway into `~/.hermes/config.yaml` and disables Nous Portal's `connections` toolset by default. Pass `--static-mcp <catalog-id>` for predefined cloud catalog servers (or `sbx mcp add <name> --url <url>` locally), launch from the Docker Cloud Console UI for custom OAuth URLs like `https://mcp.cloudflare.com/mcp`, or use `sbx --cloud secret set-custom` + `--allow-network <host>:443` for CLI-managed proxy-injected bearer auth.

See [`examples/sidecars/gog/`](../examples/sidecars/gog/) (Google Workspace, read-only + agent-owned Docs) and [`examples/sidecars/wrangler/`](../examples/sidecars/wrangler/) (read-only Cloudflare Workers) for complete mixin kits using the reusable CLI bridge.

> **Docker Cloud `--type included` note:** `--type included` requires a **single** published `kind: set` reference (it cannot upload a client-assembled multi-`--kit` set). To run `gog` + `wrangler` on `--type included`, launch the published combined set `mcavage/hermes-signal:full` (`scripts/setup-cloud.sh --kit mcavage/hermes-signal:full`). Passing `--mixin` dynamically works on paid cloud shapes (`--type micro`, etc.) and local sandboxes.
