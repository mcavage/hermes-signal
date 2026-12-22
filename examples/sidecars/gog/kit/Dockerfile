# syntax=docker/dockerfile:1
# Mixin layer: installs /etc/hermes-signal/sidecars.d/gog.conf from gog.conf
# (single source of truth), substituting only the published image ref.
ARG BASE_IMAGE=scratch
FROM ${BASE_IMAGE}
ARG GOG_IMAGE=docker.io/REPLACE_ME/hermes-sidecar-gog:latest
USER root
COPY gog.conf /etc/hermes-signal/sidecars.d/gog.conf
RUN sed -i "s|^IMAGE=.*|IMAGE=${GOG_IMAGE}|" /etc/hermes-signal/sidecars.d/gog.conf \
 && chmod 0644 /etc/hermes-signal/sidecars.d/gog.conf
