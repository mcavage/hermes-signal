# syntax=docker/dockerfile:1
# Mixin layer: installs /etc/hermes-signal/sidecars.d/wrangler.conf from
# wrangler.conf (single source of truth), substituting only the published image ref.
ARG BASE_IMAGE=scratch
FROM ${BASE_IMAGE}
ARG WRANGLER_IMAGE=docker.io/REPLACE_ME/hermes-sidecar-wrangler:latest
USER root
COPY wrangler.conf /etc/hermes-signal/sidecars.d/wrangler.conf
RUN sed -i "s|^IMAGE=.*|IMAGE=${WRANGLER_IMAGE}|" /etc/hermes-signal/sidecars.d/wrangler.conf \
 && chmod 0644 /etc/hermes-signal/sidecars.d/wrangler.conf
