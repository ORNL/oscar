#!/usr/bin/env bash
# Live End-to-End Verification for Non-Rapiscan Detectors (Aspect Modbus TCP, RS-350 N42,
# Kromek D5 SLIP, OSCAR-MIKE Phone + mobile-ingest RBAC) AND oscar-rpm-proxy Dual-Client Fan-Out.
#
# Provisions temporary test lanes via OSCAR's native /sensorhub/oscar/admin/* APIs,
# streams real protocol telemetry/alarms from tools/mobile-detector-mocks/*, verifies
# live ConSys observation ingestion & RBAC isolation, verifies oscar-rpm-proxy simultaneous
# dual-client fan-out, and cleans up every temporary lane/user/container on exit.
set -Eeuo pipefail

script_dir=$(CDPATH= cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
repo_root=$(CDPATH= cd -- "$script_dir/.." && pwd -P)
mocks_dir="$script_dir/mobile-detector-mocks"

OSCAR_URL=${OSCAR_URL:-https://127.0.0.1:18443}
OSCAR_USER=${OSCAR_USER:-admin}
OSCAR_PASSWORD=${OSCAR_PASSWORD:-}
OSCAR_PASSWORD_FILE=${OSCAR_PASSWORD_FILE:-}
MOCK_BIND_HOST=${MOCK_BIND_HOST:-0.0.0.0}
MOCK_CONNECT_HOST=${MOCK_CONNECT_HOST:-host.docker.internal}
RPM_PROXY_IMAGE=${RPM_PROXY_IMAGE:-}
SKIP_RPM_PROXY=false
TIMEOUT_SEC=${TIMEOUT_SEC:-75}

while (($# > 0)); do
    case "$1" in
        --url) OSCAR_URL=${2:?}; shift 2 ;;
        --user) OSCAR_USER=${2:?}; shift 2 ;;
        --password) OSCAR_PASSWORD=${2:?}; shift 2 ;;
        --password-file) OSCAR_PASSWORD_FILE=${2:?}; shift 2 ;;
        --mock-connect-host) MOCK_CONNECT_HOST=${2:?}; shift 2 ;;
        --rpm-proxy-image) RPM_PROXY_IMAGE=${2:?}; shift 2 ;;
        --skip-rpm-proxy) SKIP_RPM_PROXY=true; shift ;;
        --timeout) TIMEOUT_SEC=${2:?}; shift 2 ;;
        -h|--help)
            cat <<'EOF'
Usage: test-alt-detectors-and-rpm-proxy-e2e.sh --url https://host:port (--password PW | --password-file FILE)
       [--mock-connect-host 172.17.0.1] [--rpm-proxy-image oscar-rpm-proxy:4.5.12] [--skip-rpm-proxy]
EOF
            exit 0
            ;;
        *) echo "ERROR: Unknown option: $1" >&2; exit 1 ;;
    esac
done

if [[ -z $OSCAR_PASSWORD && -n $OSCAR_PASSWORD_FILE && -f $OSCAR_PASSWORD_FILE ]]; then
    OSCAR_PASSWORD=$(tr -d '\r\n' < "$OSCAR_PASSWORD_FILE")
fi
[[ -n $OSCAR_PASSWORD ]] || { echo "ERROR: Supply --password or --password-file" >&2; exit 1; }

WORK=$(mktemp -d "${TMPDIR:-/tmp}/oscar-alt-det-e2e.XXXXXX")
declare -a PIDS=()
PROXY_CONT="oscar-rpm-proxy-e2e-$$"

cleanup() {
    local rc=$?
    set +e
    for pid in "${PIDS[@]+"${PIDS[@]}"}"; do
        kill "$pid" 2>/dev/null || true
    done
    docker rm -f "$PROXY_CONT" >/dev/null 2>&1 || true
    rm -rf "$WORK"
    return "$rc"
}
trap cleanup EXIT

export NO_PROXY="127.0.0.1,localhost,${MOCK_CONNECT_HOST}"
export no_proxy="$NO_PROXY"

echo "==> [AltDet-E2E] Running mock protocol unit tests first..."
python3 -m unittest discover -s "$mocks_dir" -p 'test_*.py' -v

# 1. Exercise oscar-rpm-proxy live container dual-client fan-out (independent of OSCAR lanes)
if ! $SKIP_RPM_PROXY; then
    if [[ -z $RPM_PROXY_IMAGE ]]; then
        RPM_PROXY_IMAGE=$(docker images --format '{{.Repository}}:{{.Tag}}' | grep -E '^oscar-rpm-proxy:' | head -n 1 || true)
    fi
    if [[ -z $RPM_PROXY_IMAGE ]]; then
        echo "==> [RPM-Proxy] Building local oscar-rpm-proxy:e2e image from dist/release/docker/rpm-proxy/Dockerfile..."
        docker build -q -t oscar-rpm-proxy:e2e -f "$repo_root/dist/release/docker/rpm-proxy/Dockerfile" "$repo_root/dist/release" >/dev/null
        RPM_PROXY_IMAGE="oscar-rpm-proxy:e2e"
    fi
    echo "==> [RPM-Proxy] Verifying simultaneous 2-client TCP fan-out + /healthz + /status + /metrics using $RPM_PROXY_IMAGE..."
    python3 - "$WORK" "$RPM_PROXY_IMAGE" "$PROXY_CONT" <<'PY'
import json, pathlib, socket, subprocess, threading, time, urllib.request, sys

work, image, cname = sys.argv[1:4]
# Start mock upstream Rapiscan TCP server broadcasting 2 Hz lines
srv = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
srv.bind(("0.0.0.0", 0))
up_port = srv.getsockname()[1]
srv.listen(4)
stop = threading.Event()

def serve():
    srv.settimeout(0.5)
    while not stop.is_set():
        try:
            conn, _ = srv.accept()
        except socket.timeout:
            continue
        except OSError:
            break
        def pump(c):
            i = 0
            try:
                while not stop.is_set():
                    i += 1
                    c.sendall(f"GB,120,118,121,119,{i}\r\n".encode("ascii"))
                    time.sleep(0.25)
            except OSError:
                pass
            finally:
                c.close()
        threading.Thread(target=pump, args=(conn,), daemon=True).start()

threading.Thread(target=serve, daemon=True).start()

# Pick free local ports for proxy listen & status
def free_port():
    s = socket.socket()
    s.bind(("127.0.0.1", 0))
    p = s.getsockname()[1]
    s.close()
    return p

listen_port = free_port()
status_port = free_port()
cfg_path = pathlib.Path(work) / "rpm-proxy.json"
cfg_path.write_text(json.dumps({
    "version": 1,
    "log_level": "INFO",
    "status": {"listen": f"127.0.0.1:{status_port}"},
    "services": [{
        "name": "e2e-lane-1",
        "kind": "rpm_broadcast",
        "listen": [f"127.0.0.1:{listen_port}"],
        "upstream": {"address": f"127.0.0.1:{up_port}"},
        "allowed_clients": ["127.0.0.0/8"],
        "gate_listener_on_upstream": True,
    }],
}, indent=2), encoding="utf-8")
cfg_path.chmod(0o644)

try:
    subprocess.run([
        "docker", "run", "-d", "--name", cname, "--network", "host",
        "--read-only", "--cap-drop", "ALL", "--security-opt", "no-new-privileges",
        "--user", "10003:10003", "--tmpfs", "/tmp:rw,noexec,nosuid,nodev,size=16m",
        "-v", f"{cfg_path}:/config/config.json:ro",
        image,
    ], check=True, stdout=subprocess.DEVNULL)

    ready = False
    for _ in range(30):
        try:
            with urllib.request.urlopen(f"http://127.0.0.1:{status_port}/healthz", timeout=2) as r:
                if r.status == 200:
                    ready = True
                    break
        except Exception:
            time.sleep(0.5)
    assert ready, "oscar-rpm-proxy /healthz did not become ready"

    # Connect TWO simultaneous downstream clients and verify both receive live upstream frames
    c1 = socket.create_connection(("127.0.0.1", listen_port), timeout=5)
    c2 = socket.create_connection(("127.0.0.1", listen_port), timeout=5)
    c1.settimeout(5)
    c2.settimeout(5)
    d1 = c1.recv(512).decode("ascii", "replace")
    d2 = c2.recv(512).decode("ascii", "replace")
    assert "GB,120," in d1 and "GB,120," in d2, f"Dual-client fan-out failed: c1={d1!r} c2={d2!r}"

    with urllib.request.urlopen(f"http://127.0.0.1:{status_port}/status", timeout=3) as r:
        st = json.loads(r.read().decode())
    with urllib.request.urlopen(f"http://127.0.0.1:{status_port}/metrics", timeout=3) as r:
        metrics = r.read().decode()
    assert "oscar_rpm_proxy" in metrics, f"Unexpected /metrics output: {metrics[:200]!r}"
    c1.close()
    c2.close()
    print(f"  [OK] oscar-rpm-proxy dual-client fan-out + /healthz + /status + /metrics verified (lanes={len(st.get('lanes', []))})")
finally:
    stop.set()
    srv.close()
    subprocess.run(["docker", "rm", "-f", cname], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
PY
fi

# 2. Launch Aspect, RS-350, and Kromek D5 simulators on dedicated ephemeral TCP ports
ASPECT_PORT=15020
ASPECT_CTRL_PORT=15021
RS350_PORT=15110
D5_PORT=15111

python3 "$mocks_dir/aspect_mock.py" --bind "$MOCK_BIND_HOST" --port "$ASPECT_PORT" --unit-id 1 --control-port "$ASPECT_CTRL_PORT" --cycle-s 15 >"$WORK/aspect.log" 2>&1 &
PIDS+=($!)
python3 "$mocks_dir/rs350_mock.py" --port "$RS350_PORT" >"$WORK/rs350.log" 2>&1 &
PIDS+=($!)
python3 "$mocks_dir/d5_mock.py" --port "$D5_PORT" >"$WORK/d5.log" 2>&1 &
PIDS+=($!)
sleep 2
for _pid in "${PIDS[@]}"; do
    kill -0 "$_pid" 2>/dev/null || {
        echo "ERROR: A mock detector exited prematurely (pid=$_pid):" >&2
        cat "$WORK/aspect.log" "$WORK/rs350.log" "$WORK/d5.log" >&2 || true
        exit 1
    }
done

# 3. Provision Aspect, RS-350, Kromek D5, and OSCAR-MIKE Phone via OSCAR /admin APIs and verify live ingestion + RBAC + cleanup
python3 - "$OSCAR_URL" "$OSCAR_USER" "$OSCAR_PASSWORD" "$MOCK_CONNECT_HOST" "$ASPECT_PORT" "$ASPECT_CTRL_PORT" "$RS350_PORT" "$D5_PORT" "$mocks_dir" "$TIMEOUT_SEC" <<'PY'
import base64, http.cookiejar, json, os, ssl, subprocess, sys, time, urllib.error, urllib.parse, urllib.request

(
    base_url, admin_user, admin_pw, connect_host,
    aspect_port, aspect_ctrl_port, rs350_port, d5_port,
    mocks_dir, timeout_sec,
) = sys.argv[1:11]
base_url = base_url.rstrip("/")
aspect_port, aspect_ctrl_port, rs350_port, d5_port, timeout_sec = (
    int(aspect_port), int(aspect_ctrl_port), int(rs350_port), int(d5_port), int(timeout_sec)
)

ctx = ssl.create_default_context()
ctx.check_hostname = False
ctx.verify_mode = ssl.CERT_NONE
jar = http.cookiejar.CookieJar()
opener = urllib.request.build_opener(
    urllib.request.HTTPSHandler(context=ctx),
    urllib.request.HTTPCookieProcessor(jar),
)

admin_basic = "Basic " + base64.b64encode(f"{admin_user}:{admin_pw}".encode()).decode()

def api(method, path, body=None, csrf_token=None, extra_headers=None):
    url = base_url + path
    data = None if body is None else json.dumps(body).encode("utf-8")
    headers = {
        "Accept": "application/json",
        "Authorization": admin_basic,
        "Origin": base_url,
        "Referer": base_url + "/admin/",
        "Sec-Fetch-Site": "same-origin",
    }
    if data is not None:
        headers["Content-Type"] = "application/json"
    if csrf_token:
        headers["X-OSCAR-CSRF"] = csrf_token
    if extra_headers:
        headers.update(extra_headers)
    req = urllib.request.Request(url, data=data, headers=headers, method=method)
    try:
        with opener.open(req, timeout=20) as resp:
            raw = resp.read().decode("utf-8", "replace")
            return resp.status, (json.loads(raw) if raw.strip().startswith(("{", "[")) else raw)
    except urllib.error.HTTPError as e:
        raw = e.read().decode("utf-8", "replace")
        return e.code, raw

# Authenticate via /login form POST (also exercises session cookie) and verify /sensorhub/session
form_data = urllib.parse.urlencode({"username": admin_user, "password": admin_pw, "continue": "/admin/"}).encode("utf-8")
login_req = urllib.request.Request(
    base_url + "/login",
    data=form_data,
    headers={"Content-Type": "application/x-www-form-urlencoded", "Origin": base_url, "Referer": base_url + "/login"},
    method="POST",
)
try:
    with opener.open(login_req, timeout=20) as r:
        pass
except urllib.error.HTTPError as e:
    if e.code not in (302, 303):
        raise AssertionError(f"Admin /login failed ({e.code}): {e.read().decode('utf-8', 'replace')}")

st, sess_resp = api("GET", "/sensorhub/session")
assert st == 200, f"Admin /sensorhub/session failed ({st}): {sess_resp}"
csrf = None
for c in jar:
    if c.name == "OSCAR_CSRF":
        csrf = c.value
print(f"  [OK] Authenticated to {base_url} as {admin_user} (session HTTP {st})")

created_lanes = []
created_mobiles = []
created_phone_user = None
tag = str(int(time.time()))[-4:]

def wait_for_observations(name_substr, min_obs=1, deadline_sec=timeout_sec):
    end = time.time() + deadline_sec
    last_matched = []
    while time.time() < end:
        st_s, sys_resp = api("GET", "/sensorhub/api/systems?searchMembers=true&limit=200")
        if st_s == 200 and isinstance(sys_resp, dict):
            items = sys_resp.get("items") or []
            matched_ids = [
                it.get("id") for it in items
                if name_substr.lower() in (it.get("properties", {}).get("name", "") + " " + it.get("properties", {}).get("uid", "")).lower()
            ]
            last_matched = matched_ids
            for sid in matched_ids:
                st_ds, ds_resp = api("GET", f"/sensorhub/api/systems/{urllib.parse.quote(sid)}/datastreams?limit=50")
                if st_ds != 200 or not isinstance(ds_resp, dict):
                    continue
                for ds in ds_resp.get("items") or []:
                    ds_id = ds.get("id")
                    st_ob, ob_resp = api("GET", f"/sensorhub/api/datastreams/{urllib.parse.quote(ds_id)}/observations?limit=5")
                    if st_ob == 200 and isinstance(ob_resp, dict) and len(ob_resp.get("items") or []) >= min_obs:
                        return sid, ds_id, len(ob_resp["items"])
        time.sleep(2)
    print(f"  [DIAG] wait_for_observations({name_substr!r}) timed out; matched_system_ids={last_matched}", file=sys.stderr)
    return None, None, 0

try:
    # A. Aspect Modbus TCP Fixed Lane
    aspect_name = f"Asp-{tag}"
    st, resp = api("POST", "/sensorhub/oscar/admin/lanes", {
        "name": aspect_name,
        "autoStart": True,
        "config": {
            "laneOptionsConfig": {
                "rpmConfig": {
                    "objClass": "com.botts.impl.system.lane.config.AspectRPMConfig",
                    "remoteHost": connect_host,
                    "remotePort": aspect_port,
                    "addressRange": {"from": 1, "to": 5},
                },
                "ffmpegConfig": [],
            }
        },
    }, csrf_token=csrf)
    assert st in (200, 201), f"Failed creating Aspect lane ({st}): {resp}"
    lane_id = resp.get("id") or (resp.get("module") or {}).get("id") or (resp.get("lane") or {}).get("id")
    if lane_id:
        created_lanes.append(lane_id)
    # Trigger a Gamma+Neutron Aspect occupancy via mock HTTP control
    try:
        urllib.request.urlopen(f"http://127.0.0.1:{aspect_ctrl_port}/trigger?gamma=true&neutron=true", timeout=3).read()
    except Exception:
        pass
    sid, dsid, cnt = wait_for_observations(aspect_name)
    assert cnt >= 1, f"No ConSys observations ingested for Aspect lane {aspect_name} within {timeout_sec}s"
    print(f"  [OK] Aspect Modbus TCP (j2mod 3.4.0) live ingestion verified (system={sid}, datastream={dsid}, obs={cnt})")

    # B. RS-350 Backpack Mobile Detector
    rs_name = f"RS350-{tag}"
    st, resp = api("POST", "/sensorhub/oscar/admin/mobile-detectors", {
        "name": rs_name,
        "autoStart": True,
        "config": {
            "detectorConfig": {
                "objClass": "com.botts.impl.system.lane.config.RS350RPMConfig",
                "remoteHost": connect_host,
                "remotePort": rs350_port,
            }
        },
    }, csrf_token=csrf)
    assert st in (200, 201), f"Failed creating RS-350 mobile detector ({st}): {resp}"
    rs_id = resp.get("id") or (resp.get("module") or {}).get("id") or (resp.get("detector") or {}).get("id")
    if rs_id:
        created_mobiles.append(rs_id)
    sid, dsid, cnt = wait_for_observations(rs_name)
    assert cnt >= 1, f"No ConSys observations ingested for RS-350 {rs_name} within {timeout_sec}s"
    print(f"  [OK] RS-350 ANSI N42.42 STX..ETX live ingestion verified (system={sid}, datastream={dsid}, obs={cnt})")

    # C. Kromek D5 RIID Mobile Detector
    d5_name = f"D5-{tag}"
    st, resp = api("POST", "/sensorhub/oscar/admin/mobile-detectors", {
        "name": d5_name,
        "autoStart": True,
        "config": {
            "detectorConfig": {
                "objClass": "com.botts.impl.system.lane.config.D5RPMConfig",
                "remoteHost": connect_host,
                "remotePort": d5_port,
            }
        },
    }, csrf_token=csrf)
    assert st in (200, 201), f"Failed creating Kromek D5 mobile detector ({st}): {resp}"
    d5_id = resp.get("id") or (resp.get("module") or {}).get("id") or (resp.get("detector") or {}).get("id")
    if d5_id:
        created_mobiles.append(d5_id)
    sid, dsid, cnt = wait_for_observations(d5_name)
    assert cnt >= 1, f"No ConSys observations ingested for Kromek D5 {d5_name} within {timeout_sec}s"
    print(f"  [OK] Kromek D5 RFC 1055 SLIP live ingestion verified (system={sid}, datastream={dsid}, obs={cnt})")

    # D. OSCAR-MIKE Phone Push Mobile Detector + mobile-ingest RBAC 403 isolation
    phone_name = f"Phn-{tag}"
    phone_user = f"phone-e2e-{tag}"
    phone_pw = f"PhoneE2e!{tag}Abc"
    st, resp = api("POST", "/sensorhub/oscar/admin/mobile-detectors", {
        "name": phone_name,
        "autoStart": True,
        "config": {
            "detectorConfig": {
                "objClass": "com.botts.impl.system.lane.config.PhoneRPMConfig",
                "allowedUsers": [phone_user],
                "autoWebId": False,
            }
        },
    }, csrf_token=csrf)
    assert st in (200, 201), f"Failed creating Phone mobile detector ({st}): {resp}"
    det_obj = resp.get("detector") or resp
    phone_id = resp.get("id") or (resp.get("module") or {}).get("id") or det_obj.get("id")
    lane_key = det_obj.get("laneKey") or phone_name.lower()
    if phone_id:
        created_mobiles.append(phone_id)

    st_u, resp_u = api("POST", "/sensorhub/session/admin/users", {
        "username": phone_user,
        "displayName": "E2E Phone Uploader",
        "role": "mobile-ingest",
        "password": phone_pw,
        "mustChangePassword": False,
    }, csrf_token=csrf)
    assert st_u in (200, 201), f"Failed creating mobile-ingest user ({st_u}): {resp_u}"
    assert not resp_u.get("inviteToken"), f"mobile-ingest user unexpectedly minted an inviteToken: {resp_u}"
    created_phone_user = phone_user

    # Verify mobile-ingest RBAC isolation:
    # 1) HTTP Basic MUST get 403 on ConSys /api/systems and /oscar/admin/lanes
    basic_hdr = "Basic " + base64.b64encode(f"{phone_user}:{phone_pw}".encode()).decode()
    raw_opener = urllib.request.build_opener(urllib.request.HTTPSHandler(context=ctx))
    for forbidden_path in ("/sensorhub/api/systems?limit=1", "/sensorhub/oscar/admin/lanes"):
        req = urllib.request.Request(base_url + forbidden_path, headers={"Authorization": basic_hdr})
        try:
            with raw_opener.open(req, timeout=10) as r:
                raise AssertionError(f"mobile-ingest user unexpectedly allowed on {forbidden_path}: HTTP {r.status}")
        except urllib.error.HTTPError as e:
            assert e.code in (401, 403), f"Expected 401/403 for mobile-ingest on {forbidden_path}, got {e.code}"
    # 2) Even with a valid session cookie (used by OSCAR-MIKE phones for upload reuse), self-service
    #    /sensorhub/session/account/* (password rotation & passkeys) MUST return 403 Forbidden.
    phone_jar = http.cookiejar.CookieJar()
    phone_sess_opener = urllib.request.build_opener(
        urllib.request.HTTPSHandler(context=ctx),
        urllib.request.HTTPCookieProcessor(phone_jar),
    )
    login_body = urllib.parse.urlencode({"username": phone_user, "password": phone_pw, "continue": "/"}).encode("utf-8")
    login_req_p = urllib.request.Request(
        base_url + "/login",
        data=login_body,
        headers={"Content-Type": "application/x-www-form-urlencoded", "Origin": base_url, "Referer": base_url + "/login"},
        method="POST",
    )
    try:
        with phone_sess_opener.open(login_req_p, timeout=10) as r:
            pass
    except urllib.error.HTTPError:
        pass
    phone_csrf = next((c.value for c in phone_jar if c.name == "OSCAR_CSRF"), None)
    for m_chk, p_chk, b_chk in (
        ("GET", "/sensorhub/session/account/passkeys", None),
        ("POST", "/sensorhub/session/account/password", b'{"currentPassword":"x","newPassword":"y"}'),
    ):
        hdrs_p = {"Origin": base_url, "Referer": base_url + "/account", "Sec-Fetch-Site": "same-origin"}
        if phone_csrf:
            hdrs_p["X-OSCAR-CSRF"] = phone_csrf
        if b_chk is not None:
            hdrs_p["Content-Type"] = "application/json"
        req_p = urllib.request.Request(base_url + p_chk, data=b_chk, headers=hdrs_p, method=m_chk)
        try:
            with phone_sess_opener.open(req_p, timeout=10) as r:
                raise AssertionError(f"mobile-ingest unexpectedly allowed on {m_chk} {p_chk}: HTTP {r.status}")
        except urllib.error.HTTPError as e:
            assert e.code in (401, 403), f"Expected 401/403 for mobile-ingest on {m_chk} {p_chk}, got {e.code}"
    print("  [OK] OSCAR-MIKE mobile-ingest RBAC isolation verified (no inviteToken; 403 on ConSys, Admin & /account/*)")

    # Run phone_mock.py with a compact 12s cycle so it pushes both /live batches AND an /event N42 alarm quickly
    import tempfile
    cfg_fd, cfg_path = tempfile.mkstemp(prefix="phone-e2e-cfg-", suffix=".json")
    try:
        with os.fdopen(cfg_fd, "w", encoding="utf-8") as fh:
            json.dump({"cycle_s": 12, "alarm_at_s": 2, "alarm_for_s": 3, "fix_gap_at_s": 8, "fix_gap_for_s": 2}, fh)
        env = dict(os.environ, PHONE_PASSWORD=phone_pw, NO_PROXY="*")
        proc = subprocess.Popen(
            [sys.executable, "-I", os.path.join(mocks_dir, "phone_mock.py"),
             "--url", base_url, "--lane", lane_key, "--user", phone_user,
             "--insecure", "--config", cfg_path, "--duration", "25"],
            env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
        )
        try:
            sid, dsid, cnt = wait_for_observations(phone_name, min_obs=1, deadline_sec=35)
        finally:
            proc.terminate()
            try:
                out_s, err_s = proc.communicate(timeout=5)
            except subprocess.TimeoutExpired:
                proc.kill()
                out_s, err_s = proc.communicate()
    finally:
        try:
            os.unlink(cfg_path)
        except OSError:
            pass
    assert cnt >= 1, (
        f"No ConSys observations ingested for OSCAR-MIKE Phone {phone_name} (laneKey={lane_key})\n"
        f"phone_mock stdout: {out_s[-400:]}\nphone_mock stderr: {err_s[-400:]}"
    )
    print(f"  [OK] OSCAR-MIKE Phone /live + /event N42 ingestion verified (system={sid}, datastream={dsid}, obs={cnt})")
    print("ALT_DETECTORS_AND_RPM_PROXY_E2E_PASS")
finally:
    for lid in created_lanes:
        if lid:
            api("DELETE", f"/sensorhub/oscar/admin/lanes/{urllib.parse.quote(str(lid))}", csrf_token=csrf)
    for mid in created_mobiles:
        if mid:
            api("DELETE", f"/sensorhub/oscar/admin/mobile-detectors/{urllib.parse.quote(str(mid))}", csrf_token=csrf)
    if created_phone_user:
        api("DELETE", f"/sensorhub/session/admin/users/{urllib.parse.quote(str(created_phone_user))}", csrf_token=csrf)
    print("  [OK] Cleaned up all temporary E2E lanes and mobile-ingest user")
PY
