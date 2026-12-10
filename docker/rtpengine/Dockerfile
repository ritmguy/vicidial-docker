# syntax=docker/dockerfile:1
# Media relay paired with the edge proxy (docker-compose.cluster.yaml).
#
# Debian trixie's own rtpengine package, pinned by version, on the same
# digest-pinned base as the VICIdial images -- not an unpinned third-party image.
# Userspace forwarding only: the in-kernel fast path needs the xt_RTPENGINE
# module on the host, which (like DAHDI) would be another DKMS build to keep
# working; for two dialers' worth of calls userspace is ample.
ARG BASE_IMAGE=debian:trixie-slim@sha256:020c0d20b9880058cbe785a9db107156c3c75c2ac944a6aa7ab59f2add76a7bd
FROM ${BASE_IMAGE}

ARG RTPENGINE_VER=12.5.1.31-1
ENV DEBIAN_FRONTEND=noninteractive

RUN apt-get update -y && \
    apt-get install -y --no-install-recommends rtpengine-daemon=${RTPENGINE_VER} && \
    rm -rf /var/lib/apt/lists/*

COPY --chmod=0755 rtpengine/entrypoint.sh /entrypoint.sh
ENTRYPOINT ["/entrypoint.sh"]
