# syntax=docker/dockerfile:1
# Edge SIP proxy for the cluster option (docker-compose.cluster.yaml).
#
# OpenSIPS 3.6 LTS from the OpenSIPS project's own apt repository, on the same
# digest-pinned Debian trixie base as the VICIdial images -- not a third-party
# Docker Hub build. The repository key is pinned by SHA256 (fingerprint
# 6173 E83A E316 1724 CC8A 73F7 81CE 21E7 049A D65B) and the packages by exact
# version, so a rebuild cannot silently pick up a different OpenSIPS.
ARG BASE_IMAGE=debian:trixie-slim@sha256:020c0d20b9880058cbe785a9db107156c3c75c2ac944a6aa7ab59f2add76a7bd
FROM ${BASE_IMAGE}

ARG OPENSIPS_VER=3.6.10-1
ARG OPENSIPS_CLI_VER=0.4.1-1
ARG OPENSIPS_KEY_SHA256=ff596e24d67187fce2d6634a727a97693000d6a1acb3dd1615e89b76b06ae26d
ENV DEBIAN_FRONTEND=noninteractive

# dispatcher keeps its destination list in a database; a local SQLite file built
# from the package's own schema avoids adding OpenSIPS tables to VICIdial's
# database. The MySQL module is only for the read-only phones lookup.
RUN apt-get update -y && \
    apt-get install -y --no-install-recommends ca-certificates curl sqlite3 && \
    curl -fsSL -o /usr/share/keyrings/opensips-org.gpg https://apt.opensips.org/opensips-org.gpg && \
    echo "${OPENSIPS_KEY_SHA256}  /usr/share/keyrings/opensips-org.gpg" | sha256sum -c - && \
    echo "deb [signed-by=/usr/share/keyrings/opensips-org.gpg] https://apt.opensips.org trixie 3.6-releases" \
        > /etc/apt/sources.list.d/opensips.list && \
    apt-get update -y && \
    apt-get install -y --no-install-recommends \
        opensips=${OPENSIPS_VER} \
        opensips-mysql-module=${OPENSIPS_VER} \
        opensips-sqlite-module=${OPENSIPS_VER} \
        opensips-sqlite-dbschema=${OPENSIPS_VER} \
        opensips-cli=${OPENSIPS_CLI_VER} && \
    apt-get purge -y curl && apt-get autoremove -y && \
    rm -rf /var/lib/apt/lists/*

# opensips-cli for inspecting the running proxy, e.g. dispatcher state:
#     docker compose ... exec opensips opensips-cli -x mi ds_list
# It talks to the MI FIFO the config opens (mi_fifo), not the CLI's default path.
RUN printf '[default]\ncommunication_type: fifo\nfifo_file: /run/opensips/opensips_fifo\n' \
        > /etc/opensips/opensips-cli.cfg

COPY --chmod=0644 proxy/opensips.cfg.tmpl /etc/opensips/opensips.cfg.tmpl
COPY --chmod=0755 proxy/entrypoint.sh /entrypoint.sh

ENTRYPOINT ["/entrypoint.sh"]
