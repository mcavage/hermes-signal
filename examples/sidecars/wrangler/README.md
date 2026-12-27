# Isolated Read-Only Cloudflare `wrangler` Mixin Sidecar

Runs Cloudflare's [`wrangler`](https://developers.cloudflare.com/workers/wrangler/) CLI on a Docker Hardened Image (`dhi.io/node:24-debian13-dev`) in an isolated sidecar container (`hs-wrangler`) using the reusable CLI-over-HTTP bridge (`examples/sidecars/cli-bridge/cli-bridge-server.py`) and an `sbx` mixin kit.

- **Credentials stay out of `hs-hermes`:** stored in `/var/lib/hermes-signal/sidecars/wrangler` (uid `1003`, mode `0700`, persisted on `hermes-data` across nightly rotations).
- **Strict read-only allowlist enforced at the bridge:** allows `whoami`, `deployments list|view|status`, `versions list|view`, `tail`, `d1 list|info`, `kv namespace list`, `kv key list|get`, `r2 bucket list|info`, `pages project list`, `pages deployment list|tail`, `queues list`, `vectorize list`, `hyperdrive list`, and `secret list` (names only). Blocks `deploy`, `delete`, `rollback`, `login`, `logout`, `put`, `create`, `execute`, and `--config`/`-c`.
- **~12 MB idle RAM:** the Python bridge idles quietly until Hermes runs a `wrangler` command, then spawns Node/wrangler with a 90s timeout.
- **Normal CLI UX for Hermes:** `CLI_SHIM=wrangler` mounts `hs-cli-shim` at `/usr/local/bin/wrangler:ro` inside `hs-hermes`, authenticated by `HS_BRIDGE_TOKEN` + `HS_ALLOWED_CLIENT_IP=172.30.0.10`.

## 1. Launch with the published mixin (no build needed)

CI publishes multi-arch (`amd64` + `arm64`) images daily to `mcavage/hermes-signal-runtime:wrangler` and `mcavage/hermes-signal-wrangler:latest`:

```bash
scripts/setup-cloud.sh --mixin mcavage/hermes-signal-wrangler:latest
```

Or with raw `sbx` commands:

```bash
sbx --cloud run --detach --type included --ttl none --name hermes-signal \
  -v hermes-data:/var/lib/hermes-signal \
  --kit mcavage/hermes-signal-wrangler:latest \
  mcavage/hermes-signal:latest
```

*(To preserve the mixin on nightly root-VM rotations, pass `--mixin mcavage/hermes-signal-wrangler:latest` to `scripts/setup-rotator.sh` as well — `setup-cloud.sh` forwards it automatically.)*

<details>
<summary>Or build &amp; push your own copy from source</summary>

From the repo root (requires `docker login dhi.io` for the DHI Node base):

```bash
docker buildx build --platform linux/amd64,linux/arm64 \
  -f examples/sidecars/wrangler/Dockerfile \
  -t docker.io/<your-user>/hermes-sidecar-wrangler:latest --push .

docker buildx build examples/sidecars/wrangler/kit \
  -f examples/sidecars/wrangler/kit/wrangler-mixin.yaml \
  --build-arg wranglerImage=docker.io/<your-user>/hermes-sidecar-wrangler:latest \
  --platform linux/amd64,linux/arm64 \
  -t docker.io/<your-user>/hermes-wrangler-mixin:latest --push
```

</details>

## 2. Authenticate via `sbx --cloud secret set-custom` (recommended — token never enters the sandbox)

Create a scoped **Read-only** Cloudflare API token at [dash.cloudflare.com/profile/api-tokens](https://dash.cloudflare.com/profile/api-tokens) (e.g. Workers Scripts: Read, Workers Tail/Observability: Read, Workers Builds: Read, Account Settings: Read) and store it in Docker Cloud Secrets bound ONLY to `api.cloudflare.com` with a per-sandbox random placeholder (passed only to `hs-wrangler` via `PASS_ENV=CLOUDFLARE_API_TOKEN`, never to `hs-hermes`):

```bash
read -r -s -p "Cloudflare Read-Only Token: " CF_TOKEN && echo
printf '%s' "$CF_TOKEN" | sbx --cloud secret set-custom \
  --name cloudflare-wrangler \
  --host api.cloudflare.com \
  --header Authorization \
  --format 'Bearer %s' \
  --env CLOUDFLARE_API_TOKEN \
  --placeholder 'cf-{rand}' \
  --value-stdin
unset CF_TOKEN
```

*(Alternatively, you can store a token file inside `hs-wrangler`'s private `/data/.token` at `uid 1003`, mode `0600`; if your token spans multiple Cloudflare accounts, write your Account ID to `/var/lib/hermes-signal/sidecars/wrangler/.account-id` with `1003:1003` / `0600`.)*

## 3. Verify from `hs-hermes`

```bash
sbx --cloud exec hermes-signal hermes-signal doctor
sbx --cloud exec hermes-signal docker exec hs-hermes wrangler whoami
sbx --cloud exec hermes-signal docker exec hs-hermes wrangler deployments list --name <worker>
sbx --cloud exec hermes-signal docker exec hs-hermes wrangler deploy          # blocked (HTTP 403, exit 126)
sbx --cloud exec hermes-signal docker exec hs-hermes wrangler login           # blocked (HTTP 403, exit 126)
```
