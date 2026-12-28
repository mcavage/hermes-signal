# syntax=docker/dockerfile:1
#
# Isolated read-only Cloudflare Wrangler sidecar for hermes-signal.
#
# Build from the repo root (so it can copy the reusable cli-bridge-server.py):
#   docker buildx build --platform linux/amd64,linux/arm64 \
#     -f examples/sidecars/wrangler/Dockerfile \
#     -t docker.io/<your-user>/hermes-sidecar-wrangler:latest --push .
ARG BASE=dhi.io/node:24-debian13-dev
FROM ${BASE}
ARG WRANGLER_VERSION=4.177.0
USER root
RUN set -eux; \
    apt-get update && apt-get install -y --no-install-recommends \
      bash ca-certificates python3 \
 && rm -rf /var/lib/apt/lists/*; \
    mkdir -p /opt/wrangler /usr/local/bin; \
    npm install --prefix /opt/wrangler --no-audit --no-fund --omit=dev \
      "wrangler@${WRANGLER_VERSION}"; \
    ln -sf /opt/wrangler/node_modules/.bin/wrangler /usr/local/bin/wrangler; \
    npm cache clean --force || true; \
    rm -rf /root/.npm /tmp/* /tmp/.[!.]*; \
    echo 'wrangler:x:1003:1003::/data:/bin/bash' >> /etc/passwd; \
    echo 'wrangler:x:1003:' >> /etc/group; \
    install -d -o 1003 -g 1003 -m 0700 /data /data/.config; \
    chmod 1777 /tmp; \
    WRANGLER_SEND_METRICS=false HOME=/tmp /usr/local/bin/wrangler --version

COPY --chmod=0755 examples/sidecars/cli-bridge/cli-bridge-server.py /opt/cli-bridge/server.py
COPY --chmod=0644 examples/sidecars/wrangler/wrangler-policy.py /opt/cli-bridge/wrangler-policy.py
COPY --chmod=0755 examples/sidecars/wrangler/entrypoint.sh /opt/cli-bridge/entrypoint.sh

ENV CLI_BIN=/usr/local/bin/wrangler \
    CLI_PORT=8080 \
    CLI_TIMEOUT_SECS=90 \
    CLI_ALLOW_SUBCOMMANDS="whoami,--version,-v,--help,-h,deployments list,deployments view,deployments status,versions list,versions view,tail,d1 list,d1 info,d1 execute,kv namespace list,kv key list,kv key get,r2 bucket list,r2 bucket info,pages project list,pages deployment list,pages deployment tail,queues list,vectorize list,vectorize get,hyperdrive list,hyperdrive get,workflows list,workflows describe,workflows instances list,workflows instances describe,secret list" \
    CLI_DENY_SUBCOMMANDS="login,logout,deploy,delete,publish,rollback,init,dev,setup,types,cert,put,create,bulk" \
    CLI_DENY_FLAGS="-c,--config,--cwd,--env-file,--inspector-port,--install-skills,--profile" \
    CLI_ALLOW_CALLER_ENV="CLOUDFLARE_ACCOUNT_ID=^[a-fA-F0-9]{32}$" \
    CLI_POLICY_HOOK=/opt/cli-bridge/wrangler-policy.py \
    HOME=/data \
    XDG_CONFIG_HOME=/data/.config \
    TMPDIR=/tmp \
    WRANGLER_SEND_METRICS=false \
    WRANGLER_LOG=log \
    WRANGLER_LOG_PATH=/tmp/wrangler.log \
    NO_COLOR=1

WORKDIR /tmp
USER 1003:1003
ENTRYPOINT ["/opt/cli-bridge/entrypoint.sh"]
