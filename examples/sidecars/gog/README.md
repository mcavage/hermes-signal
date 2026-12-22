# Isolated `gog` (Google Workspace) Mixin Sidecar

Runs [`openclaw/gogcli`](https://github.com/openclaw/gogcli) in an isolated sidecar container (`hs-gog`) using the reusable CLI-over-HTTP bridge (`examples/sidecars/cli-bridge/cli-bridge-server.py`) and an `sbx` mixin kit.

- **OAuth tokens stay out of `hs-hermes`:** stored in `/var/lib/hermes-signal/sidecars/gog` (uid `1002`, mode `0700`).
- **Explicit subcommand allowlist:** `CLI_ALLOW_SUBCOMMANDS=gmail,calendar,drive,docs,sheets,slides,contacts,tasks` + `CLI_DENY_SUBCOMMANDS=auth`, authenticated by `HS_BRIDGE_TOKEN` + `HS_ALLOWED_CLIENT_IP=172.30.0.10`.
- **Normal CLI UX for Hermes:** `CLI_SHIM=gog` mounts `hs-cli-shim` at `/usr/local/bin/gog:ro` inside `hs-hermes`.

## 1. Build & push the sidecar image

From the repo root:

```bash
docker buildx build --platform linux/amd64,linux/arm64 \
  -f examples/sidecars/gog/Dockerfile \
  -t docker.io/<your-user>/hermes-sidecar-gog:latest --push .
```

## 2. Build & compose the mixin kit

```bash
docker buildx build examples/sidecars/gog/kit \
  -f examples/sidecars/gog/kit/gog-mixin.yaml \
  --build-arg gogImage=docker.io/<your-user>/hermes-sidecar-gog:latest \
  --platform linux/amd64,linux/arm64 \
  -t docker.io/<your-user>/hermes-gog-mixin:latest --push
```

Compose `docker.io/<your-user>/hermes-gog-mixin:latest` alongside `mcavage/hermes-signal-workload` and `docker/inference` in a `kind: set` kit (or pass `--kit` when launching).

## 3. Authenticate once from the admin shell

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
