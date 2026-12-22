# syntax=docker/dockerfile:1
#
# Isolated Google Workspace (`gog` / openclaw/gogcli) sidecar for hermes-signal.
#
# Build from the repo root (so it can copy the reusable cli-bridge-server.py):
#   docker buildx build --platform linux/amd64,linux/arm64 \
#     -f examples/sidecars/gog/Dockerfile \
#     -t docker.io/<your-user>/hermes-sidecar-gog:latest --push .
#
# Swap the gogcli download step for any other CLI (o365/m365, stripe, linear,
# aws, ...) and set CLI_BIN + CLI_DENY_SUBCOMMANDS to reuse this exact pattern.
ARG BASE=dhi.io/debian-base:trixie-dev
FROM ${BASE}
ARG TARGETARCH
ARG GOG_VERSION=0.49.0
ARG GOG_AMD64_SHA256=f9e382a102ea6e0a4d5138b1f756768f9bc8b08e7d9fd84e22915cbd70ab5244
ARG GOG_ARM64_SHA256=200c935e4d9fdc52106d7e29cdd0a845cfe27a15815cb6a47d9470a204487105
USER root
RUN set -eux; \
    apt-get update && apt-get install -y --no-install-recommends \
      bash ca-certificates curl python3 \
 && rm -rf /var/lib/apt/lists/*; \
    mkdir -p /usr/local/bin; \
    case "${TARGETARCH}" in \
      amd64) sha="${GOG_AMD64_SHA256}" ;; \
      arm64) sha="${GOG_ARM64_SHA256}" ;; \
      *) echo "unsupported TARGETARCH: ${TARGETARCH}" >&2; exit 1 ;; \
    esac; \
    url="https://github.com/openclaw/gogcli/releases/download/v${GOG_VERSION}/gogcli_${GOG_VERSION}_linux_${TARGETARCH}.tar.gz"; \
    curl -fsSL --retry 3 -o /tmp/gog.tar.gz "$url"; \
    echo "${sha}  /tmp/gog.tar.gz" | sha256sum -c -; \
    tar -xzf /tmp/gog.tar.gz -C /usr/local/bin gog; \
    chmod 0755 /usr/local/bin/gog; \
    rm -f /tmp/gog.tar.gz; \
    apt-get purge -y --auto-remove curl && rm -rf /var/lib/apt/lists/*; \
    echo 'gog:x:1002:1002::/data:/bin/bash' >> /etc/passwd; \
    echo 'gog:x:1002:' >> /etc/group; \
    install -d -o 1002 -g 1002 -m 0700 /data; \
    chmod 1777 /tmp; \
    /usr/local/bin/gog --version

COPY --chmod=0755 examples/sidecars/cli-bridge/cli-bridge-server.py /opt/cli-bridge/server.py
COPY --chmod=0755 examples/sidecars/gog/entrypoint.sh /opt/cli-bridge/entrypoint.sh

ENV CLI_BIN=/usr/local/bin/gog \
    CLI_PORT=8080 \
    CLI_ALLOW_SUBCOMMANDS=gmail,calendar,drive,docs,sheets,slides,contacts,tasks \
    CLI_DENY_SUBCOMMANDS=auth \
    GOG_HOME=/data \
    GOG_KEYRING_BACKEND=file \
    DBUS_SESSION_BUS_ADDRESS=disabled:

USER 1002:1002
ENTRYPOINT ["/opt/cli-bridge/entrypoint.sh"]
