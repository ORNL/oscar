FROM golang:1.24-alpine@sha256:8bee1901f1e530bfb4a7850aa7a479d17ae3a18beb6e09064ed54cfd245b7191 AS builder

RUN apk add --no-cache ca-certificates

WORKDIR /src
COPY docker/academy-proxy/go.mod ./
COPY docker/academy-proxy/main.go docker/academy-proxy/ui.go ./

RUN CGO_ENABLED=0 GOOS=linux go build -trimpath -ldflags="-s -w" -o /out/oscar-academy-proxy .

FROM scratch

ARG OSCAR_VERSION=local

LABEL org.opencontainers.image.title="OSCAR Academy Multi-Tenant Edge Proxy" \
      org.opencontainers.image.description="Zero-dependency reverse proxy routing trainees to isolated per-user OSCAR Academy sandbox sessions" \
      org.opencontainers.image.version="${OSCAR_VERSION}"

COPY --from=builder /etc/ssl/certs/ca-certificates.crt /etc/ssl/certs/ca-certificates.crt
COPY --from=builder /out/oscar-academy-proxy /oscar-academy-proxy

USER 10004:10004

EXPOSE 8445

HEALTHCHECK --interval=15s --timeout=5s --start-period=5s --retries=3 \
    CMD ["/oscar-academy-proxy", "-healthcheck"]

ENTRYPOINT ["/oscar-academy-proxy"]
