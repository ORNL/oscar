# Multi-architecture (linux/amd64 + linux/arm64) PostgreSQL 19 + PostGIS 3.7 image
# built directly on the official Debian Trixie PostgreSQL image and PGDG packages.
# Published as ghcr.io/ornl/postgis:19-3.7 so Apple Silicon macOS and ARM64 Linux
# users can run native PostgreSQL 19 + PostGIS 3.7 without x86_64 emulation.
FROM postgres:19-trixie@sha256:4ea94de574c17f0372722806c949757050fbb1cd7648410fe45d6bba275cc00e

LABEL org.opencontainers.image.title="ORNL Multi-Arch PostGIS (PostgreSQL 19 + PostGIS 3.7)" \
      org.opencontainers.image.description="Hardened native linux/amd64 and linux/arm64 PostgreSQL 19 (Debian Trixie) with PGDG PostGIS 3.7" \
      org.opencontainers.image.source="https://github.com/ORNL/oscar" \
      org.opencontainers.image.url="https://github.com/ORNL/oscar" \
      org.opencontainers.image.vendor="Oak Ridge National Laboratory" \
      org.opencontainers.image.licenses="MPL-2.0"

ENV POSTGIS_MAJOR=3 \
    POSTGIS_VERSION=3.7.0

RUN export DEBIAN_FRONTEND=noninteractive \
    && apt-get update \
    && apt-get upgrade -y --no-install-recommends -o Dpkg::Options::="--force-confold" \
    && apt-get install -y --no-install-recommends \
        postgresql-${PG_MAJOR}-postgis-${POSTGIS_MAJOR} \
        postgresql-${PG_MAJOR}-postgis-${POSTGIS_MAJOR}-scripts \
    && rm -rf /var/lib/apt/lists/* \
    && find / -xdev -perm /6000 -type f -exec chmod a-s {} +

RUN mkdir -p /docker-entrypoint-initdb.d
COPY 10_postgis.sh /docker-entrypoint-initdb.d/10_postgis.sh
COPY update-postgis.sh /usr/local/bin/update-postgis.sh
RUN chmod 0644 /docker-entrypoint-initdb.d/10_postgis.sh \
    && chmod 0755 /usr/local/bin/update-postgis.sh
