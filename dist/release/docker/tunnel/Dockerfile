FROM docker.io/tailscale/tailscale:v1.106.6@sha256:b6f00ab1c0a8423591e587847c58ac21f64c043fc644a161a7f85791dbd94f45 AS tailscale-bin

FROM nginx/nginx-unprivileged:1.31.11-alpine@sha256:7ed6972cf804e680256d3dabe6e60e74eb47ea5ca385e9bb82e49d534cc9d6c5

USER root

ARG OSCAR_VERSION=local
ARG TUNNEL_UID=10002
ARG TUNNEL_GID=10002

LABEL org.opencontainers.image.title="OSCAR Remote Access Tunnel (Headscale/WireGuard)" \
      org.opencontainers.image.version="${OSCAR_VERSION}"

RUN apk upgrade --no-cache \
    && apk add --no-cache ca-certificates tzdata \
    && addgroup -g "${TUNNEL_GID}" -S oscartunnel \
    && adduser -u "${TUNNEL_UID}" -G oscartunnel -H -D -s /sbin/nologin oscartunnel \
    && install -d -o "${TUNNEL_UID}" -g "${TUNNEL_GID}" -m 0700 /var/lib/tailscale

COPY --from=tailscale-bin --chown=root:root /usr/local/bin/tailscaled /usr/local/bin/tailscaled
COPY --from=tailscale-bin --chown=root:root /usr/local/bin/tailscale /usr/local/bin/tailscale
COPY --chown=root:root docker/tunnel/entrypoint.sh /usr/local/bin/oscar-tunnel-entrypoint
RUN chmod 0555 /usr/local/bin/tailscaled /usr/local/bin/tailscale /usr/local/bin/oscar-tunnel-entrypoint

USER oscartunnel:oscartunnel
WORKDIR /tmp/tunnel

ENTRYPOINT ["/usr/local/bin/oscar-tunnel-entrypoint"]
