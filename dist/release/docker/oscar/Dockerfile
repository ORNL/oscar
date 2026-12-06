# Keep MediaMTX pinned to 1.12.2: newer gortsplib releases (1.17.x–1.21.x) trigger
# TCP interleaved RTP sequence/FU-A corruption with physical Reolink RTSP cameras.
FROM bluenviron/mediamtx:1.12.2@sha256:691bd1d4cef49226d1d3c86db2e9abe1fe8c7f98547cdc77d1c464637adadb6e AS mediamtx-bin

FROM eclipse-temurin:27.0.1.1_4-jre-resolute@sha256:76868e7c0f4a3fe21d1a86c2736fc2d0cf0e486b5164a0ca05e2c7044f9bbcab AS app-tree

COPY --chown=root:root osh-node-oscar/ /opt/oscar/
RUN find /opt/oscar -type d -exec chmod 0555 {} + \
    && find /opt/oscar -type f -exec chmod 0444 {} +

FROM eclipse-temurin:27.0.1.1_4-jre-resolute@sha256:76868e7c0f4a3fe21d1a86c2736fc2d0cf0e486b5164a0ca05e2c7044f9bbcab

ARG OSCAR_VERSION=local
ARG OSCAR_UID=10001
ARG OSCAR_GID=10001

LABEL org.opencontainers.image.title="OSCAR" \
      org.opencontainers.image.version="${OSCAR_VERSION}"

ENV OSCAR_VERSION="${OSCAR_VERSION}"

COPY --chown=root:root docker/oscar/atomic-publish.c /tmp/oscar-atomic-publish.c

RUN apt-get update \
    && apt-get install --yes --no-install-recommends curl ca-certificates tzdata pigz gcc libc6-dev \
    && gcc -O2 -Wall -Wextra -Werror -o /usr/local/bin/oscar-atomic-publish /tmp/oscar-atomic-publish.c \
    && sha256sum /tmp/oscar-atomic-publish.c | awk '{print $1}' > /usr/local/share/oscar-atomic-publish.source.sha256 \
    && chmod 0555 /usr/local/bin/oscar-atomic-publish \
    && chmod 0444 /usr/local/share/oscar-atomic-publish.source.sha256 \
    && rm -f /tmp/oscar-atomic-publish.c \
    && apt-get purge --yes --auto-remove gcc libc6-dev \
    && rm -rf /var/lib/apt/lists/* \
    && groupadd --gid "${OSCAR_GID}" oscar \
    && useradd --uid "${OSCAR_UID}" --gid "${OSCAR_GID}" --home-dir /var/lib/oscar --shell /usr/sbin/nologin oscar

COPY --from=app-tree --chown=root:root /opt/oscar/ /opt/oscar/
COPY --from=mediamtx-bin --chown=root:root /mediamtx /usr/local/bin/mediamtx
COPY --chown=root:root docker/oscar/entrypoint.sh /usr/local/bin/oscar-entrypoint
COPY --chown=root:root docker/oscar/archive-object-helper.sh /usr/local/bin/oscar-archive-object

RUN chmod 0555 /usr/local/bin/mediamtx /usr/local/bin/oscar-entrypoint /usr/local/bin/oscar-archive-object \
    && install --directory --owner=oscar --group=oscar --mode=0700 \
        /var/lib/oscar /run/oscar-native \
    && install --directory --owner=root --group=root --mode=0555 /run/oscar-ups /run/oscar-host-health

USER oscar:oscar
WORKDIR /var/lib/oscar

EXPOSE 8282
ENTRYPOINT ["/usr/local/bin/oscar-entrypoint"]
