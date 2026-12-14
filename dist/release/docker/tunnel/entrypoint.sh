#!/bin/sh
set -eu

KEY_FILE="${TUNNEL_AUTH_KEY_MOUNT:-/run/secrets/tunnel_auth_key}"
SANDBOX_PORT="${OSCAR_SANDBOX_PORT:-8444}"
TUNNEL_MODE="${TUNNEL_MODE:-site}"
TUNNEL_SERVE_PORT="${TUNNEL_SERVE_PORT:-18445}"
TUNNEL_UPSTREAM="${TUNNEL_UPSTREAM:-tcp://academy-proxy:8445}"
TUNNEL_ADVERTISE_TAGS="${TUNNEL_ADVERTISE_TAGS:-}"
STATE_ROOT="/var/lib/tailscale"
NODE_STATE_DIR="${STATE_ROOT}/node"
STATE_FILE="${NODE_STATE_DIR}/tailscaled.state"
SOCKET_PATH="/tmp/tunnel/tailscaled.sock"

if [ -z "${TUNNEL_DOMAIN:-}" ]; then
    echo "ERROR: TUNNEL_DOMAIN is required." >&2
    exit 1
fi

if [ -z "${TUNNEL_SERVICE:-}" ]; then
    echo "ERROR: TUNNEL_SERVICE is required." >&2
    exit 1
fi

LOGIN_URL="${TUNNEL_LOGIN_URL:-https://vpn.${TUNNEL_DOMAIN}}"

case "${SANDBOX_PORT}" in
    ''|*[!0-9]*) SANDBOX_PORT=8444 ;;
esac

if [ "${TUNNEL_MODE}" != "academy" ]; then
    mkdir -p \
        /tmp/tunnel/nginx/body \
        /tmp/tunnel/nginx/proxy \
        /tmp/tunnel/nginx/fastcgi \
        /tmp/tunnel/nginx/uwsgi \
        /tmp/tunnel/nginx/scgi \
        /tmp/tunnel/nginx/html \
        "${NODE_STATE_DIR}"
    chmod 0700 /tmp/tunnel/nginx "${NODE_STATE_DIR}" 2>/dev/null || true

    LIVE_URL="https://${TUNNEL_SERVICE}.${TUNNEL_DOMAIN}"

    cat >/tmp/tunnel/nginx/html/__oscar_sandbox_offline.html <<EOF
<!doctype html>
<html lang="en">
<head>
  <meta charset="utf-8">
  <meta name="viewport" content="width=device-width, initial-scale=1">
  <title>Practice Sandbox Stopped | OSCAR</title>
  <style>
    :root { color-scheme: light; font-family: system-ui, -apple-system, Segoe UI, Roboto, sans-serif; }
    body { margin: 0; min-height: 100vh; display: grid; place-items: center; background: #f8fafc; color: #0f172a; padding: 24px; }
    main { max-width: 560px; background: #ffffff; border: 1px solid #f59e0b; border-radius: 12px; padding: 28px; box-shadow: 0 10px 25px rgba(15, 23, 42, 0.08); }
    .badge { display: inline-block; background: #fef3c7; color: #92400e; font-weight: 700; font-size: 0.78rem; padding: 4px 10px; border-radius: 999px; margin-bottom: 12px; }
    h1 { margin: 0 0 10px; font-size: 1.35rem; }
    p { margin: 0 0 14px; line-height: 1.5; color: #334155; font-size: 0.95rem; }
    .actions { display: flex; gap: 10px; flex-wrap: wrap; margin-top: 18px; }
    a.primary, button.secondary { text-decoration: none; border-radius: 8px; padding: 10px 16px; font-weight: 700; font-size: 0.9rem; cursor: pointer; }
    a.primary { background: #d97706; color: #ffffff; border: none; }
    button.secondary { background: #ffffff; color: #1e293b; border: 1px solid #cbd5e1; }
  </style>
</head>
<body>
  <main>
    <span class="badge">TRAINING SANDBOX — STOPPED</span>
    <h1>Practice Sandbox is currently stopped</h1>
    <p>OSCAR's isolated Practice Sandbox automatically shuts down and wipes all disposable practice volumes after 120 minutes (or when stopped) so server memory is never held overnight.</p>
    <p>To start a fresh 120-minute practice session in 1 click, open the live OSCAR console, click <strong>Guided Walkthrough</strong> (or <strong>Help ?</strong>), and click <strong>Launch Practice Sandbox</strong>.</p>
    <div class="actions">
      <a class="primary" href="${LIVE_URL}">Open Live OSCAR Console (${TUNNEL_SERVICE}.${TUNNEL_DOMAIN})</a>
      <button type="button" class="secondary" onclick="window.location.reload()">Reload Page</button>
    </div>
  </main>
</body>
</html>
EOF

    cat >/tmp/tunnel/nginx/nginx.conf <<EOF
worker_processes 1;
pid /tmp/tunnel/nginx/nginx.pid;
error_log /dev/stderr warn;

events {
    worker_connections 256;
}

http {
    include /etc/nginx/mime.types;
    default_type application/octet-stream;
    access_log off;

    client_body_temp_path /tmp/tunnel/nginx/body;
    proxy_temp_path /tmp/tunnel/nginx/proxy;
    fastcgi_temp_path /tmp/tunnel/nginx/fastcgi;
    uwsgi_temp_path /tmp/tunnel/nginx/uwsgi;
    scgi_temp_path /tmp/tunnel/nginx/scgi;

    map \$http_upgrade \$connection_upgrade {
        default upgrade;
        '' "";
    }

    map \$http_host \$public_host {
        default \$http_host;
        '' \$host;
    }

    server {
        listen 127.0.0.1:18444;
        server_name _;
        client_max_body_size 2g;

        error_page 502 504 =503 /__oscar_sandbox_offline.html;

        location = /__oscar_sandbox_offline.html {
            internal;
            root /tmp/tunnel/nginx/html;
            add_header Cache-Control "no-store" always;
        }

        location / {
            proxy_pass https://host.docker.internal:${SANDBOX_PORT};
            proxy_ssl_verify off;
            proxy_http_version 1.1;
            proxy_intercept_errors off;
            proxy_set_header Host \$public_host;
            proxy_set_header X-Forwarded-Host \$public_host;
            proxy_set_header X-Forwarded-Proto https;
            proxy_set_header X-Oscar-Tunnel-Secret "";
            proxy_set_header Upgrade \$http_upgrade;
            proxy_set_header Connection \$connection_upgrade;
            proxy_connect_timeout 3s;
            proxy_read_timeout 3600s;
            proxy_send_timeout 3600s;
            proxy_buffering off;
            proxy_request_buffering off;
        }
    }
}
EOF

    nginx -t -p /tmp/tunnel/nginx -c /tmp/tunnel/nginx/nginx.conf -e /dev/stderr >/dev/null 2>&1
    nginx -p /tmp/tunnel/nginx -c /tmp/tunnel/nginx/nginx.conf -e /dev/stderr
else
    mkdir -p "${NODE_STATE_DIR}"
    chmod 0700 "${NODE_STATE_DIR}" 2>/dev/null || true
fi

# Support restored flat tailscaled.state file copied into /var/lib/tailscale/tailscaled.state
if [ ! -s "${STATE_FILE}" ] && [ -s "${STATE_ROOT}/tailscaled.state" ]; then
    cp "${STATE_ROOT}/tailscaled.state" "${STATE_FILE}"
    chmod 0600 "${STATE_FILE}" 2>/dev/null || true
fi

HAD_STATE=0
if [ -s "${STATE_FILE}" ]; then
    HAD_STATE=1
fi

/usr/local/bin/tailscaled \
    --tun=userspace-networking \
    --statedir="${NODE_STATE_DIR}" \
    --socket="${SOCKET_PATH}" \
    --no-logs-no-support &
TS_PID=$!

cleanup() {
    kill "${TS_PID}" 2>/dev/null || true
    nginx -p /tmp/tunnel/nginx -c /tmp/tunnel/nginx/nginx.conf -s quit 2>/dev/null || true
    wait "${TS_PID}" 2>/dev/null || true
}
trap cleanup TERM INT

READY=0
for _ in $(seq 1 40); do
    if [ -S "${SOCKET_PATH}" ]; then
        READY=1
        break
    fi
    sleep 0.5
done
if [ "${READY}" -ne 1 ]; then
    echo "ERROR: tailscaled control socket did not appear at ${SOCKET_PATH}." >&2
    exit 1
fi

if [ "${TUNNEL_MODE}" = "academy" ]; then
    NODE_HOSTNAME="oscar-academy-${TUNNEL_SERVICE}"
else
    NODE_HOSTNAME="oscar-${TUNNEL_SERVICE}"
fi

NEEDS_LOGIN=0
if [ "${HAD_STATE}" -eq 0 ] || /usr/local/bin/tailscale --socket="${SOCKET_PATH}" status --json 2>/dev/null | grep -Eq '"BackendState"[[:space:]]*:[[:space:]]*"NeedsLogin"'; then
    NEEDS_LOGIN=1
fi

set -- \
    --login-server="${LOGIN_URL}" \
    --hostname="${NODE_HOSTNAME}" \
    --accept-dns=false
if [ -n "${TUNNEL_ADVERTISE_TAGS}" ]; then
    set -- "$@" --advertise-tags="${TUNNEL_ADVERTISE_TAGS}"
fi

if [ "${NEEDS_LOGIN}" -eq 1 ] && [ -s "${KEY_FILE}" ]; then
    CLEAN_KEY="/tmp/tunnel/auth.key"
    tr -d '\r\n ' < "${KEY_FILE}" > "${CLEAN_KEY}"
    chmod 0600 "${CLEAN_KEY}"
    /usr/local/bin/tailscale --socket="${SOCKET_PATH}" up "$@" --auth-key="file:${CLEAN_KEY}"
    rm -f "${CLEAN_KEY}"
elif [ "${HAD_STATE}" -eq 1 ]; then
    /usr/local/bin/tailscale --socket="${SOCKET_PATH}" up "$@"
else
    echo "ERROR: Neither existing Tailscale node state (${STATE_FILE}) nor enrollment auth key (${KEY_FILE}) was found." >&2
    exit 1
fi

if [ "${TUNNEL_MODE}" = "academy" ]; then
    # Expose OSCAR Academy's edge proxy strictly inside the Headscale WireGuard mesh
    # under tag:oscar-academy (enforced by Headscale Hub-and-Spoke ACLs).
    /usr/local/bin/tailscale --socket="${SOCKET_PATH}" serve --bg --tcp="${TUNNEL_SERVE_PORT}" "${TUNNEL_UPSTREAM}"
else
    # Expose OSCAR's HTTPS gateway (:443) and Practice Sandbox proxy (:18444) strictly inside
    # the Headscale WireGuard mesh (enforced by Headscale Hub-and-Spoke ACLs).
    /usr/local/bin/tailscale --socket="${SOCKET_PATH}" serve --bg --tcp=443 tcp://gateway:8443
    /usr/local/bin/tailscale --socket="${SOCKET_PATH}" serve --bg --tcp=18444 tcp://127.0.0.1:18444
fi

wait "${TS_PID}"
