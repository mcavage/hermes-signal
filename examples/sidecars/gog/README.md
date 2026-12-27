# Isolated `gog` (Google Workspace) Mixin Sidecar

Runs [`openclaw/gogcli`](https://github.com/openclaw/gogcli) in an isolated sidecar container (`hs-gog`) using the reusable CLI-over-HTTP bridge (`examples/sidecars/cli-bridge/cli-bridge-server.py`), a container-enforced policy hook (`examples/sidecars/gog/gog-policy.py`), and an `sbx` mixin kit.

- **OAuth tokens stay out of `hs-hermes`:** stored in `/var/lib/hermes-signal/sidecars/gog` (uid `1002`, mode `0700`, persisted on `hermes-data` across rotations).
- **Container-enforced read-only + agent-owned Docs policy:**
  - Read-only across Gmail, Calendar, Drive, Docs, Sheets, Slides, Contacts, and Tasks (no send/reply/draft, no calendar mutations, no drive upload/delete/move/copy).
  - Allows `gog docs create <title>` (private in My Drive root — `--parent` is blocked so docs cannot inherit folder sharing) and records each created Doc ID in `/data/.owned-docs.json` (uid `1002`, mode `0600`, invisible to `hs-hermes`).
  - Allows `gog docs write|update|insert|edit|find-replace|sed|format|...` **only** on Doc IDs in `/data/.owned-docs.json` (`--file -` stdin pipe supported; local file paths blocked).
  - **No sharing, ever:** `drive share`/`unshare`/`bulk`, `--parent`, `docs insert-person`, `docs insert-file-chip`, `gmail send`, and `auth` are all blocked with HTTP 403.
- **Normal CLI UX for Hermes:** `CLI_SHIM=gog` mounts `hs-cli-shim` at `/usr/local/bin/gog:ro` inside `hs-hermes`, authenticated by `HS_BRIDGE_TOKEN` + `HS_ALLOWED_CLIENT_IP=172.30.0.10`.

## 1. Launch with the published mixin (no build needed)

CI publishes multi-arch (`amd64` + `arm64`) images daily to `mcavage/hermes-signal-runtime:gog` and `mcavage/hermes-signal-gog:latest`:

```bash
scripts/setup-cloud.sh --mixin mcavage/hermes-signal-gog:latest
```

Compose both `gog` and `wrangler` together:

```bash
scripts/setup-cloud.sh \
  --mixin mcavage/hermes-signal-gog:latest \
  --mixin mcavage/hermes-signal-wrangler:latest
```

<details>
<summary>Or build &amp; push your own copy from source</summary>

From the repo root:

```bash
docker buildx build --platform linux/amd64,linux/arm64 \
  -f examples/sidecars/gog/Dockerfile \
  -t docker.io/<your-user>/hermes-sidecar-gog:latest --push .

docker buildx build examples/sidecars/gog/kit \
  -f examples/sidecars/gog/kit/gog-mixin.yaml \
  --build-arg gogImage=docker.io/<your-user>/hermes-sidecar-gog:latest \
  --platform linux/amd64,linux/arm64 \
  -t docker.io/<your-user>/hermes-gog-mixin:latest --push
```

</details>

## 2. Authenticate once from the admin shell

1. Create a **Desktop app** OAuth client in Google Cloud Console (enable Gmail / Calendar / Drive APIs) and download `credentials.json`.
2. Copy it directly into the sidecar's private data dir (never into `~/workspace` or `~/.hermes`):

```bash
sbx --cloud cp ./credentials.json hermes-signal:/tmp/gog-credentials.json
sbx --cloud exec hermes-signal sh -c '
  sudo install -o 1002 -g 1002 -m 0600 /tmp/gog-credentials.json /var/lib/hermes-signal/sidecars/gog/credentials.json
  rm -f /tmp/gog-credentials.json
'
```

3. Authenticate inside `hs-gog`:

```bash
sbx --cloud exec -it hermes-signal hermes-signal sidecar exec gog \
  sh -c 'GOG_KEYRING_PASSWORD="$(cat /data/.keyring-password)" gog auth credentials /data/credentials.json'

sbx --cloud exec -it hermes-signal hermes-signal sidecar exec gog \
  sh -c 'GOG_KEYRING_PASSWORD="$(cat /data/.keyring-password)" gog auth add you@gmail.com --services gmail,calendar,drive --manual'
```

4. Verify from `hs-hermes`:

```bash
sbx --cloud exec hermes-signal hermes-signal doctor
sbx --cloud exec hermes-signal docker exec hs-hermes gog gmail search "in:inbox" --max 3
sbx --cloud exec hermes-signal docker exec hs-hermes gog auth list   # blocked (HTTP 403, exit 126)
```

## Adapting for `o365` / `m365` or any other CLI

1. Copy `examples/sidecars/gog/Dockerfile` and swap the `gogcli` install for your CLI binary.
2. Set `CLI_BIN` and an explicit `CLI_ALLOW_SUBCOMMANDS=...` list (and `CLI_DENY_SUBCOMMANDS=auth,login,logout`).
3. Copy `kit/gog.conf` + `kit/gog-mixin.yaml`, set the API hosts in `network-policy@1`, pick a distinct `USER` (e.g. `1003:1003`), and publish your mixin.
