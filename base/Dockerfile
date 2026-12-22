# syntax=docker/dockerfile:1
#
# The workload image: what the sandbox itself runs. Docker's `sbx/shell` sandbox
# template (built on Docker Hardened Images, Debian 13) + a tiny admin plane
# (<5 MB on top of sbx/shell). The agent never runs here: Hermes, signal-cli and
# Chromium run in their own Docker Hardened Images containers (Dockerfile.hermes /
# .signal / .browser), which this image's admin plane pulls, firewalls, starts,
# and auto-upgrades daily at 01:00 PT.
#
# Pin the digest you tested (`docker buildx imagetools inspect sbx/shell:latest`).
ARG BASE_IMAGE=docker.io/sbx/shell:latest
FROM ${BASE_IMAGE}
USER root

# qrencode renders the Signal device-link QR in the terminal.
# PyYAML gives docker/inference's Hermes adapter YAML support on sbx/shell's
# built-in DHI Python 3.14 without replacing Python or shipping Hermes here.
RUN apt-get update \
 && apt-get install -y --no-install-recommends -o DPkg::Lock::Timeout=120 \
      qrencode ca-certificates \
 && rm -rf /var/lib/apt/lists/* \
 && python3 -m pip install --no-cache-dir --break-system-packages PyYAML \
 && mkdir -p /home/agent/.hermes /home/agent/workspace \
 && chown -R agent:agent /home/agent \
 && chmod 0700 /home/agent/.hermes

COPY --chmod=0755 bin/hermes bin/hermes-autoupdate bin/hermes-bootstrap bin/hermes-containers bin/hermes-services \
     bin/hermes-signal bin/hermes-signal-lib bin/hs-cli-shim bin/hs-state-archive /opt/hermes-signal/bin/
COPY etc/profile.sh etc/seccomp-chromium.json /etc/hermes-signal/
RUN mkdir -p /etc/hermes-signal/sidecars.d
# Where docker/inference's Hermes adapter looks for Python (see the file).
COPY --chmod=0755 etc/hermes-python /opt/hermes-agent/app/.venv/bin/python

# Every bash (interactive, login, and the non-interactive one sbx launches the
# agent through via BASH_ENV) picks up the kit environment.
RUN set -eux; \
    touch /etc/sandbox-persistent.sh; \
    grep -qF /etc/hermes-signal/profile.sh /etc/sandbox-persistent.sh \
      || printf '. /etc/hermes-signal/profile.sh\n' >> /etc/sandbox-persistent.sh; \
    printf '. /etc/hermes-signal/profile.sh\n' > /etc/profile.d/hermes-signal.sh

ENV HERMES_HOME=/home/agent/.hermes \
    PATH=/opt/hermes-signal/bin:/home/agent/.local/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin \
    SIGNAL_HTTP_URL=http://signal:8080 \
    SSL_CERT_FILE=/etc/ssl/certs/ca-certificates.crt \
    REQUESTS_CA_BUNDLE=/etc/ssl/certs/ca-certificates.crt \
    CURL_CA_BUNDLE=/etc/ssl/certs/ca-certificates.crt \
    NODE_EXTRA_CA_CERTS=/etc/ssl/certs/ca-certificates.crt \
    BASH_ENV=/etc/sandbox-persistent.sh

USER agent
WORKDIR /home/agent/workspace
ENTRYPOINT ["/opt/hermes-signal/bin/hermes"]
CMD []
