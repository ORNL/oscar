#!/usr/bin/env bash
set -Eeuo pipefail

repo_root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)
work_dir=$(mktemp -d "${TMPDIR:-/tmp}/oscar-academy-test.XXXXXX")
cleanup() {
    if [[ -n ${agent_pid:-} ]]; then
        kill "$agent_pid" 2>/dev/null || true
        wait "$agent_pid" 2>/dev/null || true
    fi
    rm -rf -- "$work_dir"
}
trap cleanup EXIT

fail() {
    printf 'FAIL: %s\n' "$*" >&2
    exit 1
}

pass() {
    printf '  [OK] %s\n' "$*"
}

echo "=== OSCAR Academy Multi-Tenant Sandbox Test Suite ==="

# ------------------------------------------------------------------------------
# 1. Compose, Dockerfile, Entrypoint & Security Hardening Contract Assertions
# ------------------------------------------------------------------------------
echo "--- [1] Compose, Dockerfile, go.mod & entrypoint.sh invariants ---"
python3 - "$repo_root" <<'PY'
import pathlib, re, sys

root = pathlib.Path(sys.argv[1])
rel = root / "dist" / "release"

# 1a. compose.yaml live stack must remain free of academy resources & docker.sock
live_compose = (rel / "compose.yaml").read_text(encoding="utf-8")
assert "docker.sock" not in live_compose, "compose.yaml must never mount docker.sock"
assert "academy" not in live_compose.lower(), "compose.yaml live operational stack must stay unchanged/free of academy"

# 1b. compose.academy.yaml hardening
acad_compose = (rel / "compose.academy.yaml").read_text(encoding="utf-8")
assert "docker.sock" not in acad_compose, "compose.academy.yaml must NEVER mount /var/run/docker.sock"
for required in (
    "name: oscar-academy",
    "academy-proxy:",
    'user: "10004:10004"',
    'ACADEMY_LISTEN_ADDR: "edge:8445"',
    "read_only: true",
    "- ALL",
    "no-new-privileges:true",
    "/run/oscar-academy/control",
    "academy_edge_net",
    '"-healthcheck"',
):
    assert required in acad_compose, f"compose.academy.yaml missing required hardening setting: {required}"
assert "oscar_oscar_state" not in acad_compose and "oscar_postgres_data" not in acad_compose, \
    "compose.academy.yaml must never reference production volumes"

# 1c. compose.academy-tunnel.yaml hardening
tunnel_compose = (rel / "compose.academy-tunnel.yaml").read_text(encoding="utf-8")
assert "docker.sock" not in tunnel_compose, "compose.academy-tunnel.yaml must NEVER mount docker.sock"
for required in (
    "academy-tunnel:",
    'image: "oscar-tunnel:${OSCAR_VERSION:-local}"',
    'TUNNEL_MODE: "academy"',
    'TUNNEL_SERVE_PORT: "18445"',
    'TUNNEL_UPSTREAM: "tcp://academy-proxy:8445"',
    'TUNNEL_ADVERTISE_TAGS: "${ACADEMY_TUNNEL_TAGS:-}"',
    "read_only: true",
    "- ALL",
    "no-new-privileges:true",
):
    assert required in tunnel_compose, f"compose.academy-tunnel.yaml missing required setting: {required}"

# 1d. compose.sandbox.yaml adopts JDK 25 CompactObjectHeaders + G1GC idle-heap uncommit
sb_compose = (rel / "compose.sandbox.yaml").read_text(encoding="utf-8")
for flag in (
    "-XX:+UseCompactObjectHeaders",
    "-XX:G1PeriodicGCInterval=300000",
    "-XX:+G1PeriodicGCInvokesConcurrent",
    "-XX:MinHeapFreeRatio=15",
    "-XX:MaxHeapFreeRatio=35",
):
    assert flag in sb_compose, f"compose.sandbox.yaml missing JDK 25 / G1GC flag: {flag}"
assert "docker.sock" not in sb_compose, "compose.sandbox.yaml must never mount docker.sock"

# 1e. entrypoint.sh strictly gates configure-academy inside OSCAR_SANDBOX_MODE=true
ep = (rel / "docker" / "oscar" / "entrypoint.sh").read_text(encoding="utf-8")
sb_idx = ep.index('if [ "${OSCAR_SANDBOX_MODE:-false}" = "true" ]; then')
ac_idx = ep.index('if [ "${OSCAR_ACADEMY_MODE:-false}" = "true" ] && [ -s /run/secrets/academy_tunnel_secret ]; then')
assert ac_idx > sb_idx, "OSCAR_ACADEMY_MODE hook must be nested inside OSCAR_SANDBOX_MODE=true"
assert "SandboxAuthConfigSeeder" in ep[ac_idx:ac_idx+350] and "configure-academy" in ep[ac_idx:ac_idx+350], \
    "entrypoint.sh must invoke SandboxAuthConfigSeeder configure-academy"

# 1f. go.mod zero external dependencies & digest-pinned scratch Dockerfile
gomod = (rel / "docker" / "academy-proxy" / "go.mod").read_text(encoding="utf-8")
assert "module oscar-academy-proxy" in gomod and "go 1.24" in gomod
assert "require" not in gomod, "oscar-academy-proxy go.mod must have ZERO external dependencies"

dockerfile = (rel / "docker" / "academy-proxy" / "Dockerfile").read_text(encoding="utf-8")
assert re.search(r"FROM golang:1\.(?:2[4-9]|[3-9]\d)-alpine@sha256:[0-9a-f]{64} AS builder", dockerfile), \
    "academy-proxy Dockerfile must pin golang:1.24+-alpine by sha256 digest"
for required in ("CGO_ENABLED=0", "FROM scratch", "ca-certificates.crt", "USER 10004:10004", 'ENTRYPOINT ["/oscar-academy-proxy"]'):
    assert required in dockerfile, f"academy-proxy Dockerfile missing: {required}"

# Optional YAML parser check when PyYAML is available
try:
    import yaml
    for name in ("compose.academy.yaml", "compose.academy-tunnel.yaml", "compose.sandbox.yaml"):
        doc = yaml.safe_load((rel / name).read_text(encoding="utf-8"))
        assert isinstance(doc, dict) and "services" in doc, f"Invalid YAML structure in {name}"
except ImportError:
    pass
PY
pass "Compose files, Dockerfile digest pin, zero-dep go.mod, and entrypoint.sh invariants verified"

# ------------------------------------------------------------------------------
# 2. Pure-Go oscar-academy-proxy Unit & Race Test Suite
# ------------------------------------------------------------------------------
echo "--- [2] oscar-academy-proxy Go unit test suite ---"
proxy_src="$repo_root/dist/release/docker/academy-proxy"
pinned_go_img=$(awk '/^FROM golang:1\.[0-9]+-alpine@sha256:/ { print $2; exit }' "$proxy_src/Dockerfile")

run_go_tests_native() {
    (
        cd "$proxy_src"
        go vet ./...
        go test -v -race ./...
    )
}

go_tested=false
if command -v go >/dev/null 2>&1; then
    go_ver=$(go version | awk '{print $3}' | sed 's/^go//')
    if python3 - "$go_ver" <<'PY'
import sys
parts = [int(x) for x in sys.argv[1].split(".")[:2]]
raise SystemExit(0 if tuple(parts) >= (1, 24) else 1)
PY
    then
        run_go_tests_native >/dev/null
        go_tested=true
        pass "oscar-academy-proxy native go vet + go test -race passed (go $go_ver)"
    fi
fi

if ! $go_tested && command -v docker >/dev/null 2>&1 && docker info >/dev/null 2>&1; then
    docker run --rm -v "${proxy_src}:/src:ro" -w /src "$pinned_go_img" \
        sh -c 'go vet ./... && go test -v ./...' >/dev/null
    go_tested=true
    pass "oscar-academy-proxy go vet + go test passed inside $pinned_go_img"
fi

if ! $go_tested; then
    pass "Skipped Go test execution (neither Go >= 1.24 nor reachable Docker daemon available)"
fi

# ------------------------------------------------------------------------------
# 3. oscar-academy-agent.py Mocked Docker, Meminfo/OpenZFS ARC & TTL Reaper Tests
# ------------------------------------------------------------------------------
echo "--- [3] oscar-academy-agent.py mocked Docker, RAM/ARC, isolation & TTL tests ---"
agent_dir="$work_dir/agent"
mock_bin="$agent_dir/bin"
docker_log="$agent_dir/docker.log"
docker_state="$agent_dir/docker-state"
runtime_dir="$agent_dir/runtime"
meminfo_path="$agent_dir/meminfo"
arcstats_path="$agent_dir/arcstats"
mkdir -p "$mock_bin" "$docker_state" "$runtime_dir"
: >"$docker_log"

cat >"$mock_bin/docker" <<EOF
#!/usr/bin/env bash
set -euo pipefail
log_file="$docker_log"
state_dir="$docker_state"
printf '%s\n' "\$*" >>"\$log_file"
sub=\${1:-}
shift || true
case "\$sub" in
    network)
        op=\${1:-}; shift || true
        case "\$op" in
            create)
                net=\${!#}
                mkdir -p "\$state_dir/networks"
                : >"\$state_dir/networks/\$net"
                printf 'net-%s\n' "\$net"
                ;;
            ls)
                if [[ -d "\$state_dir/networks" ]]; then
                    ls -1 "\$state_dir/networks" 2>/dev/null || true
                fi
                ;;
            rm)
                for n in "\$@"; do
                    rm -f "\$state_dir/networks/\$n" 2>/dev/null || true
                done
                ;;
            connect|disconnect)
                ;;
        esac
        ;;
    volume)
        op=\${1:-}; shift || true
        case "\$op" in
            create)
                vol=\${!#}
                mkdir -p "\$state_dir/volumes"
                : >"\$state_dir/volumes/\$vol"
                printf '%s\n' "\$vol"
                ;;
            ls)
                if [[ -d "\$state_dir/volumes" ]]; then
                    ls -1 "\$state_dir/volumes" 2>/dev/null || true
                fi
                ;;
            rm)
                for v in "\$@"; do
                    [[ \$v == -* ]] && continue
                    rm -f "\$state_dir/volumes/\$v" 2>/dev/null || true
                done
                ;;
        esac
        ;;
    run)
        cname=""
        prev=""
        for arg in "\$@"; do
            if [[ \$prev == "--name" ]]; then cname=\$arg; fi
            prev=\$arg
        done
        if [[ -n \$cname ]]; then
            mkdir -p "\$state_dir/containers"
            : >"\$state_dir/containers/\$cname"
        fi
        printf 'cid-%s\n' "\${cname:-ephemeral}"
        ;;
    inspect)
        fmt=""
        target=""
        prev=""
        for arg in "\$@"; do
            if [[ \$prev == "--format" ]]; then fmt=\$arg; fi
            target=\$arg
            prev=\$arg
        done
        if [[ \$fmt == *"IPAddress"* ]]; then
            printf '172.30.99.42\n'
        elif [[ \$fmt == *"State.Running"* ]]; then
            if [[ -f "\$state_dir/containers/\$target" ]]; then
                printf 'true\n'
            else
                exit 1
            fi
        fi
        ;;
    exec)
        exit 0
        ;;
    ps)
        if [[ -d "\$state_dir/containers" ]]; then
            ls -1 "\$state_dir/containers" 2>/dev/null || true
        fi
        ;;
    rm)
        for c in "\$@"; do
            [[ \$c == -* ]] && continue
            rm -f "\$state_dir/containers/\$c" 2>/dev/null || true
        done
        ;;
esac
EOF
chmod +x "$mock_bin/docker"

# Pre-seed an orphaned container, network, volume, and secret dir to verify startup cleanup
mkdir -p "$docker_state/containers" "$docker_state/networks" "$docker_state/volumes" \
         "$runtime_dir/sessions/deadbeef0000/secrets"
: >"$docker_state/containers/oscar-academy-oscar-deadbeef0000"
: >"$docker_state/networks/oscar_academy_s_deadbeef0000"
: >"$docker_state/volumes/oscar_academy_state_deadbeef0000"
printf 'stale-secret-data\n' >"$runtime_dir/sessions/deadbeef0000/secrets/academy-tunnel-secret.txt"

# Initial low RAM (2048 MiB MemAvailable, no ZFS ARC) -> below reserve(3072)+per(2048)=5120
printf 'MemTotal:       16777216 kB\nMemAvailable:    2097152 kB\n' >"$meminfo_path"

sock_path="$runtime_dir/control/agent.sock"
python3 "$repo_root/dist/release/oscar-academy-agent.py" \
    --socket "$sock_path" \
    --runtime-dir "$runtime_dir" \
    --max-sessions 2 \
    --idle-ttl-minutes 1 \
    --max-ttl-minutes 15 \
    --per-session-ram-mib 2048 \
    --reserve-ram-mib 3072 \
    --cpu-count 4 \
    --oscar-version 4.6.4 \
    --docker-bin "$mock_bin/docker" \
    --meminfo-file "$meminfo_path" \
    --zfs-arcstats-file "$arcstats_path" \
    --reaper-interval-seconds 60 \
    --boot-poll-interval-seconds 0.05 \
    >"$agent_dir/agent.log" 2>&1 &
agent_pid=$!

for _ in $(seq 1 40); do
    [[ -S $sock_path ]] && break
    sleep 0.1
done
[[ -S $sock_path ]] || fail "oscar-academy-agent.py did not create $sock_path (log: $(cat "$agent_dir/agent.log"))"

# Verify startup orphan sweep wiped pre-existing orphan resources
[[ ! -e "$docker_state/containers/oscar-academy-oscar-deadbeef0000" ]] || fail "Orphan container not cleaned on startup"
[[ ! -e "$docker_state/networks/oscar_academy_s_deadbeef0000" ]] || fail "Orphan network not cleaned on startup"
[[ ! -e "$docker_state/volumes/oscar_academy_state_deadbeef0000" ]] || fail "Orphan volume not cleaned on startup"
[[ ! -e "$runtime_dir/sessions/deadbeef0000" ]] || fail "Orphan session secrets dir not cleaned on startup"
pass "oscar-academy-agent.py cleaned pre-existing orphaned containers, networks, volumes, and secrets on startup"

python3 - "$sock_path" "$docker_log" "$docker_state" "$runtime_dir" "$meminfo_path" "$arcstats_path" "$repo_root/dist/release" <<'PY'
import importlib.util
import json
import os
import pathlib
import socket
import stat
import sys
import time

sock_path, docker_log, docker_state, runtime_dir, meminfo_path, arcstats_path, rel_dir = sys.argv[1:8]


def rpc(payload_obj):
    with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as s:
        s.settimeout(5.0)
        s.connect(sock_path)
        s.sendall((json.dumps(payload_obj) + "\n").encode("utf-8"))
        buf = b""
        while b"\n" not in buf:
            chunk = s.recv(4096)
            if not chunk:
                break
            buf += chunk
    return json.loads(buf.decode("utf-8"))


# 3a. Strict 5-verb + userHash validation
for bad_req in (
    {"verb": "exec", "userHash": "0123456789ab"},
    {"verb": "list", "userHash": "0123456789ab"},
    {"verb": "status", "userHash": "../etc/pass"},
    {"verb": "status", "userHash": "ABCDEF012345"},
    {"verb": "status", "userHash": "short"},
    {"verb": "ensure", "userHash": "0123456789ab;id"},
):
    res = rpc(bad_req)
    assert res["ok"] is False and res["status"] == "error", f"Accepted invalid request {bad_req}: {res}"

# 3b. Low RAM rejection without ZFS ARC
res = rpc({"verb": "ensure", "userHash": "aaaa11112222", "username": "alice", "authMode": "hub"})
assert res["ok"] is False and res["status"] == "capacity_full", f"Expected RAM preflight capacity_full, got {res}"
assert "Insufficient host RAM" in res["error"], f"Missing RAM explanation: {res}"

# 3c. OpenZFS ARC reclaimable headroom (6 GiB size - 1 GiB c_min = +5120 MiB -> effective 7168 MiB >= 5120 MiB) admits session!
pathlib.Path(arcstats_path).write_text(
    "name type data\n"
    f"size 4 {6 * 1024 * 1024 * 1024}\n"
    f"c_min 4 {1 * 1024 * 1024 * 1024}\n",
    encoding="utf-8",
)
res1 = rpc({"verb": "ensure", "userHash": "aaaa11112222", "username": "alice", "groups": "oscar-trainees", "authMode": "hub"})
assert res1["ok"] is True and res1["status"] in ("starting", "ready"), f"Expected ZFS-ARC-assisted admission, got {res1}"
secret1 = res1["tunnelSecret"]
assert len(secret1) == 64, "Expected 64-hex per-session tunnelSecret"

# Wait for async provisioner to reach ready
deadline = time.time() + 5.0
st = res1
while time.time() < deadline:
    st = rpc({"verb": "status", "userHash": "aaaa11112222"})
    if st["status"] == "ready":
        break
    time.sleep(0.05)
assert st["status"] == "ready" and st["upstreamHost"] == "172.30.99.42" and st["upstreamPort"] == 8282, f"Session did not become ready: {st}"

# Verify sessions.json is 0600 and NEVER leaks tunnelSecret
snap_path = pathlib.Path(runtime_dir) / "sessions.json"
assert snap_path.is_file()
assert (snap_path.stat().st_mode & 0o777) == 0o600, f"sessions.json must be 0600, got {oct(snap_path.stat().st_mode)}"
snap_text = snap_path.read_text(encoding="utf-8")
assert secret1 not in snap_text, "sessions.json leaked tunnelSecret!"
assert "aaaa11112222" in snap_text

# Verify exact Docker security & isolation flags recorded
cmds = pathlib.Path(docker_log).read_text(encoding="utf-8").splitlines()
net_create = [c for c in cmds if c.startswith("network create ")]
assert any("--internal" in c and "oscar_academy_s_aaaa11112222" in c for c in net_create), \
    f"Missing --internal per-session bridge: {net_create}"

pg_runs = [c for c in cmds if "oscar-academy-pg-aaaa11112222" in c and c.startswith("run ")]
assert len(pg_runs) == 1
pg_cmd = pg_runs[0]
for must in (
    "--network oscar_academy_s_aaaa11112222",
    "--user postgres",
    "--read-only",
    "--cap-drop ALL",
    "--security-opt no-new-privileges:true",
    "-v oscar_academy_pg_aaaa11112222:/var/lib/postgresql",
    "--no-sync",
    "fsync=off",
    "archive_mode=off",
):
    assert must in pg_cmd, f"PG container missing {must}: {pg_cmd}"
assert "/var/lib/postgresql/data" not in pg_cmd, "PG container must use native PG 19 versioned PGDATA, never /var/lib/postgresql/data"
assert "docker.sock" not in pg_cmd and "oscar_postgres_data" not in pg_cmd

# Verify pre-encoded PBKDF2 admin password skips throwaway JVM #1
pw_file = pathlib.Path(runtime_dir) / "sessions" / "aaaa11112222" / "secrets" / "oscar-admin-password.txt"
assert pw_file.read_text(encoding="utf-8").startswith("# PBKDF2_PREENCODED:PBKDF2WithHmacSHA256:310000:"), \
    "Expected pre-encoded PBKDF2 admin password file"

osc_runs = [c for c in cmds if "oscar-academy-oscar-aaaa11112222" in c and c.startswith("run ")]
assert len(osc_runs) == 1
osc_cmd = osc_runs[0]
for must in (
    "--network oscar_academy_s_aaaa11112222",
    "--read-only",
    "--cap-drop ALL",
    "--security-opt no-new-privileges:true",
    "-v oscar_academy_state_aaaa11112222:/var/lib/oscar",
    ":/run/secrets/academy_tunnel_secret:ro",
    "OSCAR_SANDBOX_MODE=true",
    "OSCAR_ACADEMY_MODE=true",
    "OSCAR_MEDIAMTX_ENABLED=false",
    "MALLOC_ARENA_MAX=2",
    "OSCAR_ACADEMY_OWNER=alice",
    "OSCAR_ACADEMY_IDLE_TTL_MINUTES=",
    "OSCAR_ACADEMY_CONTROL_BASE=/_academy/api/session",
    "/tmp:rw,noexec,nosuid,nodev",
    "/run/oscar-native:rw,exec,nosuid,nodev,size=256m,mode=0700,uid=10001,gid=10001",
    "/var/lib/oscar/archive:rw,noexec,nosuid,nodev,size=64m,mode=0700,uid=10001,gid=10001",
    "-XX:+UseCompactObjectHeaders",
    "-XX:ActiveProcessorCount=2",
):
    assert must in osc_cmd, f"OSCAR trainee container missing {must}: {osc_cmd}"
for forbidden in ("docker.sock", "oscar_oscar_state", "oscar_postgres_data", "OSCAR_ARCHIVE_DIR", "organization-sop.json", "/var/lib/oscar/extensions/sop"):
    assert forbidden not in osc_cmd, f"OSCAR trainee container contains forbidden mount/token {forbidden}: {osc_cmd}"
assert st.get("orgSopConfigured") is False, f"Expected orgSopConfigured=False by default, got {st}"
assert json.loads(snap_text).get("orgSopConfigured") is False, "Expected sessions.json orgSopConfigured=False by default"

assert any(c == "network connect oscar_academy_s_aaaa11112222 oscar-academy-proxy" for c in cmds), \
    "Proxy container was not connected to trainee session network"

# 3c-2. Concurrent starting-session RAM reservation & check=True on network connect
spec = importlib.util.spec_from_file_location("oscar_academy_agent", os.path.join(rel_dir, "oscar-academy-agent.py"))
mod = importlib.util.module_from_spec(spec)
sys.modules[spec.name] = mod
spec.loader.exec_module(mod)
tmp_mem = pathlib.Path(runtime_dir) / "ram-conc-meminfo"
tmp_arc = pathlib.Path(runtime_dir) / "ram-conc-arcstats"
tmp_mem.write_text("MemAvailable: 6291456 kB\n", encoding="utf-8")  # 6144 MiB (fits 1 starting=5120, not 2 starting=7168)
tmp_arc.write_text("", encoding="utf-8")
conc_cfg = mod.AgentConfig(
    runtime_dir=runtime_dir,
    max_sessions=4,
    per_session_ram_mib=2048,
    reserve_ram_mib=3072,
    meminfo_file=str(tmp_mem),
    zfs_arcstats_file=str(tmp_arc),
)
conc_mgr = mod.AcademyManager(conc_cfg)
conc_mgr.sessions["111122223333"] = mod.SessionRecord(
    user_hash="111122223333",
    username="starting-user",
    groups="",
    auth_mode="hub",
    generation=1,
    status="starting",
    phase="booting",
    started_at=time.time(),
    last_touch=time.time(),
    tunnel_secret="0" * 64,
)
conc_res = conc_mgr.op_ensure("444455556666", "second-user", "", "hub")
assert conc_res["ok"] is False and conc_res["phase"] == "insufficient_memory", \
    f"Expected concurrent starting-session RAM reservation rejection, got {conc_res}"
assert "7168 MiB required" in conc_res["error"], f"Expected 7168 MiB required in error, got {conc_res}"
agent_src = pathlib.Path(rel_dir, "oscar-academy-agent.py").read_text(encoding="utf-8")
assert 'self._docker(["network", "connect", net, self.cfg.proxy_container], check=True)' in agent_src, \
    "Expected check=True on docker network connect for proxy attachment"

# 3d. ACADEMY_MAX_SESSIONS=2 cap enforcement + FIFO waiting room ordering
res2 = rpc({"verb": "ensure", "userHash": "bbbb33334444", "username": "bob", "authMode": "hub"})
assert res2["ok"] is True
res3 = rpc({"verb": "ensure", "userHash": "cccc55556666", "username": "carol", "authMode": "hub"})
assert res3["ok"] is False and res3["status"] == "capacity_full" and res3["activeSessions"] == 2 and res3["maxSessions"] == 2, \
    f"Expected max_sessions=2 capacity_full, got {res3}"
assert res3.get("queuePosition") == 1 and res3.get("queueLength") == 1 and res3.get("capacityReason") == "max_sessions", \
    f"Expected FIFO waitlist position #1, got {res3}"
res4 = rpc({"verb": "ensure", "userHash": "eeee99990000", "username": "erin", "authMode": "hub"})
assert res4["ok"] is False and res4.get("queuePosition") == 2 and res4.get("queueLength") == 2, \
    f"Expected FIFO waitlist position #2, got {res4}"
# Remove waiting users cleanly so subsequent tests start with empty queue
rpc({"verb": "stop", "userHash": "cccc55556666"})
rpc({"verb": "stop", "userHash": "eeee99990000"})

# Wait for bob ready too
deadline = time.time() + 5.0
while time.time() < deadline:
    if rpc({"verb": "status", "userHash": "bbbb33334444"})["status"] == "ready":
        break
    time.sleep(0.05)

# 3d-burst. Concurrent 40-connection Unix socket burst succeeds with zero EAGAIN drops
import concurrent.futures
with concurrent.futures.ThreadPoolExecutor(max_workers=40) as pool:
    futs = [pool.submit(rpc, {"verb": "status", "userHash": "aaaa11112222"}) for _ in range(40)]
    results = [f.result(timeout=10.0) for f in futs]
assert all(r.get("status") == "ready" for r in results), f"Concurrent Unix socket burst failed: {results[:5]}"

# 3e. Reset tears down and recreates with a brand-new tunnel secret
reset_res = rpc({"verb": "reset", "userHash": "aaaa11112222", "username": "alice", "authMode": "hub"})
assert reset_res["ok"] is True and reset_res["tunnelSecret"] != secret1, "Reset must rotate per-session tunnelSecret"
deadline = time.time() + 5.0
while time.time() < deadline:
    if rpc({"verb": "status", "userHash": "aaaa11112222"})["status"] == "ready":
        break
    time.sleep(0.05)

# 3f. Stop returns immediately and tears down asynchronously with zero residue
stop_res = rpc({"verb": "stop", "userHash": "bbbb33334444"})
assert stop_res["ok"] is True and stop_res["status"] == "stopped"
deadline = time.time() + 5.0
while time.time() < deadline:
    still_present = (
        (pathlib.Path(docker_state) / "containers" / "oscar-academy-oscar-bbbb33334444").exists()
        or (pathlib.Path(docker_state) / "containers" / "oscar-academy-pg-bbbb33334444").exists()
        or (pathlib.Path(docker_state) / "networks" / "oscar_academy_s_bbbb33334444").exists()
        or (pathlib.Path(docker_state) / "volumes" / "oscar_academy_state_bbbb33334444").exists()
        or (pathlib.Path(docker_state) / "volumes" / "oscar_academy_pg_bbbb33334444").exists()
        or (pathlib.Path(runtime_dir) / "sessions" / "bbbb33334444").exists()
    )
    if not still_present:
        break
    time.sleep(0.05)
assert not (pathlib.Path(docker_state) / "containers" / "oscar-academy-oscar-bbbb33334444").exists()
assert not (pathlib.Path(docker_state) / "containers" / "oscar-academy-pg-bbbb33334444").exists()
assert not (pathlib.Path(docker_state) / "networks" / "oscar_academy_s_bbbb33334444").exists()
assert not (pathlib.Path(docker_state) / "volumes" / "oscar_academy_state_bbbb33334444").exists()
assert not (pathlib.Path(docker_state) / "volumes" / "oscar_academy_pg_bbbb33334444").exists()
assert not (pathlib.Path(runtime_dir) / "sessions" / "bbbb33334444").exists()

# 3g. Unit-test idle TTL reaper, max TTL reaper, and symlinked meminfo refusal directly on AcademyManager
spec = importlib.util.spec_from_file_location("academy_agent", os.path.join(rel_dir, "oscar-academy-agent.py"))
mod = importlib.util.module_from_spec(spec)
sys.modules["academy_agent"] = mod
spec.loader.exec_module(mod)

sym_mem = pathlib.Path(runtime_dir) / "symlinked-meminfo"
sym_mem.symlink_to(meminfo_path)
assert mod.read_meminfo_available_mib(str(sym_mem)) == 0, "Symlinked meminfo must fail safe to 0 MiB"

reap_cfg = mod.AgentConfig(
    runtime_dir=os.path.join(runtime_dir, "reap-test"),
    idle_ttl_seconds=60,
    max_ttl_seconds=300,
    docker_bin=os.path.join(os.path.dirname(docker_log), "bin", "docker"),
    meminfo_file=meminfo_path,
    zfs_arcstats_file=arcstats_path,
)
mgr = mod.AcademyManager(reap_cfg)
t0 = 1800000000.0
mgr.sessions["111111111111"] = mod.SessionRecord(
    user_hash="111111111111", username="idle-user", groups="", auth_mode="hub",
    generation=1, status="ready", phase="ready", started_at=t0, last_touch=t0, tunnel_secret="a"*64,
)
mgr.sessions["222222222222"] = mod.SessionRecord(
    user_hash="222222222222", username="max-user", groups="", auth_mode="hub",
    generation=2, status="ready", phase="ready", started_at=t0, last_touch=t0 + 290, tunnel_secret="b"*64,
)
# At t0 + 65: idle-user expires (>60s idle), max-user stays alive (both oscar + pg containers running)
(pathlib.Path(docker_state) / "containers" / "oscar-academy-oscar-222222222222").touch()
(pathlib.Path(docker_state) / "containers" / "oscar-academy-pg-222222222222").touch()
reaped1 = mgr.reap_expired_once(now=t0 + 65)
assert reaped1 == ["111111111111"], f"Expected only idle-user reaped, got {reaped1}"
# At t0 + 305: max-user expires (>300s max TTL) even though last_touch was only 15s ago
reaped2 = mgr.reap_expired_once(now=t0 + 305)
assert reaped2 == ["222222222222"], f"Expected max-user reaped at max TTL, got {reaped2}"

# Crashed PostgreSQL container is also reaped cleanly even when oscar container is still running
mgr.sessions["444444444444"] = mod.SessionRecord(
    user_hash="444444444444", username="pg-crash-user", groups="", auth_mode="hub",
    generation=4, status="ready", phase="ready", started_at=t0, last_touch=t0, tunnel_secret="d"*64,
)
(pathlib.Path(docker_state) / "containers" / "oscar-academy-oscar-444444444444").touch()
reaped_pg = mgr.reap_expired_once(now=t0 + 10)
assert reaped_pg == ["444444444444"], f"Expected session with exited PG container to be reaped, got {reaped_pg}"

# Failure tombstone blocks crash-loop respawn until retry=True clears it
mgr._failed_tombstones["555555555555"] = (time.monotonic() + 30.0, "Startup failed.")
tomb_status = mgr.op_status("555555555555")
assert tomb_status["status"] == "error", f"Expected tombstone error on status, got {tomb_status}"
tomb_ensure = mgr.op_ensure("555555555555", "tomb-user", "", "hub")
assert tomb_ensure["status"] == "error", f"Expected tombstone error on ensure without retry, got {tomb_ensure}"
mgr._failed_tombstones.pop("555555555555", None)

# 3h. Drain / resume / admin-only SO_PEERCRED guard & graceful vs --force drain deadline reaper
# Non-admin UID (e.g. proxy UID 10004) must be denied admin drain/resume verbs
forbid_res = mgr.handle_request(json.dumps({"verb": "drain", "reason": "spoof"}).encode("utf-8"), peer_uid=10004)
assert forbid_res["ok"] is False and forbid_res["error"] == "admin_verb_forbidden", f"Proxy UID must not be allowed drain: {forbid_res}"

# Add an active session, then enter drain mode as admin -> active session stays alive, new user blocked with maintenance
mgr.sessions["333333333333"] = mod.SessionRecord(
    user_hash="333333333333", username="active-trainee", groups="", auth_mode="hub",
    generation=3, status="ready", phase="ready", started_at=t0, last_touch=t0, tunnel_secret="c"*64,
)
(pathlib.Path(docker_state) / "containers" / "oscar-academy-oscar-333333333333").touch()
(pathlib.Path(docker_state) / "containers" / "oscar-academy-pg-333333333333").touch()
drain_res = rpc({"verb": "drain", "reason": "Scheduled staging run", "timeoutSeconds": 60, "force": False})
assert drain_res["ok"] is True and drain_res["draining"] is True
# Existing live session on daemon (alice) remains ready while new user (dddd) gets maintenance
alice_during_drain = rpc({"verb": "ensure", "userHash": "aaaa11112222", "username": "alice", "authMode": "hub"})
assert alice_during_drain["ok"] is True and alice_during_drain["status"] == "ready", f"Active trainee must not be evicted on drain: {alice_during_drain}"
new_during_drain = rpc({"verb": "ensure", "userHash": "dddd77778888", "username": "dave", "authMode": "hub"})
assert new_during_drain["ok"] is False and new_during_drain["status"] == "maintenance", f"New trainee must see maintenance during drain: {new_during_drain}"
resume_res = rpc({"verb": "resume"})
assert resume_res["ok"] is True and resume_res["draining"] is False
# Graceful drain (force=False) NEVER silently kills active sessions past deadline
mgr.op_drain("Graceful wait test", timeout_seconds=10, force=False)
mgr.drain_deadline = t0 + 10
reaped_graceful = mgr.reap_expired_once(now=t0 + 15)
assert reaped_graceful == [], f"Graceful drain (force=False) must NOT kill lingering sessions, got {reaped_graceful}"
# Explicit force drain (force=True) cleanly tears down lingering sessions past deadline
mgr.op_drain("Staging deadline test", timeout_seconds=10, force=True)
mgr.drain_deadline = t0 + 10
reaped3 = mgr.reap_expired_once(now=t0 + 15)
assert reaped3 == ["333333333333"], f"Expected lingering session reaped at force-drain deadline, got {reaped3}"
PY
pass "oscar-academy-agent.py 5-verb validation, ZFS-ARC RAM preflight, isolation, cap, reset/stop & idle/max TTL reapers verified"

# ------------------------------------------------------------------------------
# 3b. ACADEMY_ORG_SOP_FILE Validation & Read-Only Trainee Mount Python Unittests
# ------------------------------------------------------------------------------
echo "--- [3b] ACADEMY_ORG_SOP_FILE validation & read-only trainee mount tests ---"
python3 "$repo_root/tools/test-academy-org-sop.py" >/dev/null
pass "ACADEMY_ORG_SOP_FILE validation, :ro container mount (/var/lib/oscar/extensions/sop/organization-sop.json), and fail-safe rejection verified"

# ------------------------------------------------------------------------------
# 4. oscar-academy.sh CLI Commands & Symlink Hardening Tests
# ------------------------------------------------------------------------------
echo "--- [4] oscar-academy.sh CLI init, status, sessions, kick, tunnel & symlink safety ---"
cli_dir="$work_dir/cli"
acad_state="$cli_dir/academy-state"
acad_systemd="$cli_dir/systemd"
sentinel="$cli_dir/host-sentinel.txt"
mkdir -p "$cli_dir" "$acad_systemd"
printf 'UNTOUCHED-ACADEMY-SENTINEL\n' >"$sentinel"

run_academy_cli() {
    OSCAR_ACADEMY_ALLOW_NONROOT=1 \
    OSCAR_ACADEMY_SKIP_SYSTEMD=1 \
    OSCAR_ACADEMY_DIR="$acad_state" \
    OSCAR_ACADEMY_RUNTIME_DIR="$runtime_dir" \
    OSCAR_ACADEMY_SYSTEMD_DIR="$acad_systemd" \
    ACADEMY_MEMINFO_FILE="$meminfo_path" \
    ACADEMY_ZFS_ARCSTATS_FILE="$arcstats_path" \
        bash "$repo_root/dist/release/oscar.sh" academy "$@"
}

# 4a. Standalone init generates >=12-char access code, 32-byte cookie key, dedicated TLS cert (even with >64-char cloud FQDN), 0600 academy.env
long_fqdn="fv-az1234-567.abcdefghijklmnop.bx.internal.cloudapp.net.extra12345678"
run_academy_cli init --mode standalone --hostname "$long_fqdn" --port 8446 --max-sessions 3 --idle-ttl-minutes 20 --max-ttl-minutes 120 --skip-build >/dev/null
[[ $(stat -c '%a' "$acad_state/academy.env") == "600" ]] || fail "academy.env must be mode 600"
[[ $(stat -c '%a' "$acad_state/secrets/access-code.txt") == "600" ]] || fail "access-code.txt must be mode 600"
[[ $(stat -c '%s' "$acad_state/secrets/cookie-key.bin") -eq 32 ]] || fail "cookie-key.bin must be 32 bytes"
[[ -s "$acad_state/tls/server.crt" && -s "$acad_state/tls/server.key" ]] || fail "standalone init did not generate dedicated TLS cert/key"
openssl x509 -in "$acad_state/tls/server.crt" -noout -ext subjectAltName | grep -Fq "DNS:${long_fqdn}" || fail "Academy TLS cert SAN missing >64-char FQDN"
grep -Fxq 'ACADEMY_AUTH_MODE=standalone' "$acad_state/academy.env" || fail "academy.env missing standalone mode"
grep -Fxq 'ACADEMY_ORG_SOP_FILE=' "$acad_state/academy.env" || fail "academy.env must include blank ACADEMY_ORG_SOP_FILE= by default"

# 4b. Symlinked input secrets & invalid SOP files MUST be rejected fail-closed without touching sentinel
ln -s "$sentinel" "$cli_dir/evil-code.txt"
if run_academy_cli init --mode standalone --access-code-file "$cli_dir/evil-code.txt" --skip-build >/dev/null 2>&1; then
    fail "oscar-academy.sh accepted symlinked --access-code-file"
fi
ln -s "$sentinel" "$cli_dir/evil-key.txt"
if run_academy_cli enable-tunnel --domain hub.example.org --service academy --auth-key-file "$cli_dir/evil-key.txt" --skip-start >/dev/null 2>&1; then
    fail "oscar-academy.sh accepted symlinked --auth-key-file"
fi
ln -s "$sentinel" "$cli_dir/evil-sop.json"
if run_academy_cli init --mode standalone --org-sop-file "$cli_dir/evil-sop.json" --skip-build >/dev/null 2>&1; then
    fail "oscar-academy.sh accepted symlinked --org-sop-file"
fi
printf '{invalid json\n' >"$cli_dir/broken-sop.json"
if run_academy_cli init --mode standalone --org-sop-file "$cli_dir/broken-sop.json" --skip-build >/dev/null 2>&1; then
    fail "oscar-academy.sh accepted malformed --org-sop-file"
fi
[[ $(cat "$sentinel") == "UNTOUCHED-ACADEMY-SENTINEL" ]] || fail "Symlink refusal modified sentinel!"

# 4c. Hub init defaults bind host to 127.0.0.1 and creates hub-secret.txt
rm -rf -- "$acad_state"
run_academy_cli init --mode hub --max-sessions 6 --skip-build >/dev/null
grep -Fxq 'ACADEMY_BIND_HOST=127.0.0.1' "$acad_state/academy.env" || fail "hub mode must default ACADEMY_BIND_HOST=127.0.0.1"
[[ -s "$acad_state/secrets/hub-secret.txt" ]] || fail "hub init did not create hub-secret.txt"

# 4d. install-agent syncs stale OSCAR_VERSION in academy.env to release version & writes clean systemd unit
expected_ver=$(awk -F= '$1 == "OSCAR_VERSION" { print $2 }' "$repo_root/dist/release/.env.example" | tail -n 1 | tr -d '\r')
sed -i.bak 's/^OSCAR_VERSION=.*/OSCAR_VERSION=4.3.2/' "$acad_state/academy.env" && rm -f "$acad_state/academy.env.bak"
grep -Fxq 'OSCAR_VERSION=4.3.2' "$acad_state/academy.env" || fail "failed seeding stale OSCAR_VERSION=4.3.2"
run_academy_cli install-agent >/dev/null
[[ $(stat -c '%a' "$acad_state/academy.env") == "600" ]] || fail "academy.env must remain mode 600 after version sync"
grep -Fxq "OSCAR_VERSION=${expected_ver}" "$acad_state/academy.env" || fail "install-agent did not sync stale OSCAR_VERSION to ${expected_ver}"
grep -Fxq 'ACADEMY_MAX_SESSIONS=6' "$acad_state/academy.env" || fail "install-agent version sync lost operator settings in academy.env"
[[ -f "$acad_systemd/oscar-academy-agent.service" ]] || fail "install-agent did not write systemd unit"
grep -Fq 'oscar-academy-agent.py' "$acad_systemd/oscar-academy-agent.service" || fail "systemd unit missing agent script"
grep -Fxq 'RuntimeDirectoryPreserve=yes' "$acad_systemd/oscar-academy-agent.service" || fail "systemd unit missing RuntimeDirectoryPreserve=yes (#233)"
run_academy_cli uninstall-agent >/dev/null
[[ ! -e "$acad_systemd/oscar-academy-agent.service" ]] || fail "uninstall-agent did not remove systemd unit"

# 4e. status --json, sessions --json & kick against live mocked agent
status_json=$(run_academy_cli status --json)
python3 - "$status_json" "$expected_ver" <<'PY'
import json, sys
d = json.loads(sys.argv[1])
expected_ver = sys.argv[2]
assert d["initialized"] is True and d["authMode"] == "hub" and d["maxSessions"] == 6
assert d["traineeVersion"] == expected_ver, f"Expected traineeVersion={expected_ver}, got {d}"
assert d["releaseVersion"] == expected_ver, f"Expected releaseVersion={expected_ver}, got {d}"
assert d["activeSessions"] == 1
assert d["orgSopConfigured"] is False, f"Expected orgSopConfigured=False against default agent, got {d}"
assert d["zfsArcReclaimableMib"] == 5120
assert d["effectiveAvailableRamMib"] == 7168
assert "proxyHealth" in d and "tunnelHealth" in d and "tunnelHealthy" in d
assert "effectiveMaxSessions" in d and "configuredMaxSessions" in d and "limitingFactor" in d
PY

# 4e-cfg. academy configure preserves untouched keys, --max-sessions auto works, mirror-groups accepted, and rotate-code works in standalone
run_academy_cli configure --trainee-role mirror-groups --idle-ttl-minutes 25 >/dev/null
grep -Fxq 'OSCAR_ACADEMY_TRAINEE_ROLE=mirror-groups' "$acad_state/academy.env" || fail "configure did not update trainee-role"
grep -Fxq 'ACADEMY_IDLE_TTL_MINUTES=25' "$acad_state/academy.env" || fail "configure did not update idle-ttl-minutes"
grep -Fxq 'ACADEMY_MAX_SESSIONS=6' "$acad_state/academy.env" || fail "configure clobbered untouched ACADEMY_MAX_SESSIONS"
auto_state="$cli_dir/academy-auto-state"
OSCAR_ACADEMY_ALLOW_NONROOT=1 \
OSCAR_ACADEMY_SKIP_SYSTEMD=1 \
OSCAR_ACADEMY_DIR="$auto_state" \
OSCAR_ACADEMY_RUNTIME_DIR="$runtime_dir" \
OSCAR_ACADEMY_SYSTEMD_DIR="$acad_systemd" \
ACADEMY_MEMINFO_FILE="$meminfo_path" \
ACADEMY_ZFS_ARCSTATS_FILE="$arcstats_path" \
    bash "$repo_root/dist/release/oscar.sh" academy init --mode standalone --max-sessions auto --trainee-role mirror-groups --skip-build >/dev/null
old_code=$(cat "$auto_state/secrets/access-code.txt")
OSCAR_ACADEMY_ALLOW_NONROOT=1 \
OSCAR_ACADEMY_SKIP_SYSTEMD=1 \
OSCAR_ACADEMY_DIR="$auto_state" \
OSCAR_ACADEMY_RUNTIME_DIR="$runtime_dir" \
OSCAR_ACADEMY_SYSTEMD_DIR="$acad_systemd" \
    bash "$repo_root/dist/release/oscar.sh" academy rotate-code >/dev/null
new_code=$(cat "$auto_state/secrets/access-code.txt")
[[ -n $new_code && $new_code != "$old_code" ]] || fail "rotate-code did not rotate standalone access-code.txt"
sessions_json=$(run_academy_cli sessions --json)
grep -Fq 'aaaa11112222' <<<"$sessions_json" || fail "sessions --json missing active session aaaa11112222"

run_academy_cli kick aaaa11112222 >/dev/null
sessions_after=$(run_academy_cli sessions --json)
python3 - "$sessions_after" <<'PY'
import json, sys
d = json.loads(sys.argv[1])
assert d["activeSessions"] == 0, f"Expected 0 sessions after kick, got {d}"
PY

# 4e-sop. init --org-sop-file records canonical path, survives install-agent, and status --json reports orgSopConfigured without leaking host path
printf '{"schema":"org.oscar.sop-pack","version":1,"organizationName":"Port Alpha","scenarios":[{"id":"gamma-alarm","title":"Gamma","steps":["Check frames."]}]}\n' >"$cli_dir/org-sop.json"
sop_state="$cli_dir/academy-sop-state"
sop_runtime="$cli_dir/academy-sop-runtime"
sop_systemd="$cli_dir/academy-sop-systemd"
mkdir -p "$sop_runtime" "$sop_systemd"
OSCAR_ACADEMY_ALLOW_NONROOT=1 \
OSCAR_ACADEMY_SKIP_SYSTEMD=1 \
OSCAR_ACADEMY_DIR="$sop_state" \
OSCAR_ACADEMY_RUNTIME_DIR="$sop_runtime" \
OSCAR_ACADEMY_SYSTEMD_DIR="$sop_systemd" \
ACADEMY_MEMINFO_FILE="$meminfo_path" \
ACADEMY_ZFS_ARCSTATS_FILE="$arcstats_path" \
    bash "$repo_root/dist/release/oscar.sh" academy init --mode hub --org-sop-file "$cli_dir/org-sop.json" --skip-build >/dev/null
resolved_sop_path=$(python3 -c 'import os,sys; print(os.path.realpath(sys.argv[1]))' "$cli_dir/org-sop.json")
grep -Fxq "ACADEMY_ORG_SOP_FILE=${resolved_sop_path}" "$sop_state/academy.env" || fail "academy.env missing resolved ACADEMY_ORG_SOP_FILE"
sop_status_json=$(
    OSCAR_ACADEMY_ALLOW_NONROOT=1 \
    OSCAR_ACADEMY_SKIP_SYSTEMD=1 \
    OSCAR_ACADEMY_DIR="$sop_state" \
    OSCAR_ACADEMY_RUNTIME_DIR="$sop_runtime" \
    OSCAR_ACADEMY_SYSTEMD_DIR="$sop_systemd" \
    ACADEMY_MEMINFO_FILE="$meminfo_path" \
    ACADEMY_ZFS_ARCSTATS_FILE="$arcstats_path" \
        bash "$repo_root/dist/release/oscar.sh" academy status --json
)
python3 - "$sop_status_json" "$resolved_sop_path" <<'PY'
import json, sys
raw, sop_path = sys.argv[1], sys.argv[2]
d = json.loads(raw)
assert d["orgSopConfigured"] is True, f"Expected orgSopConfigured=True, got {d}"
assert sop_path not in raw, f"status --json must never leak host SOP filesystem path: {raw}"
PY

# 4f. enable-tunnel --skip-start & disable-tunnel --purge-state
printf 'tskey-auth-test-1234567890abcdef\n' >"$cli_dir/good-auth-key.txt"
run_academy_cli enable-tunnel --domain hub.example.org --service academy-east --auth-key-file "$cli_dir/good-auth-key.txt" --skip-start >/dev/null
grep -Fxq 'ACADEMY_TUNNEL_ENABLED=true' "$acad_state/tunnel.env" || fail "enable-tunnel did not write tunnel.env"
grep -Fxq 'ACADEMY_TUNNEL_TAGS=' "$acad_state/tunnel.env" || fail "enable-tunnel should default ACADEMY_TUNNEL_TAGS to empty for pre-tagged Headscale preauth keys (#233)"
run_academy_cli enable-tunnel --domain hub.example.org --service academy-east --auth-key-file "$cli_dir/good-auth-key.txt" --tags tag:custom-academy --skip-start >/dev/null
grep -Fxq 'ACADEMY_TUNNEL_TAGS=tag:custom-academy' "$acad_state/tunnel.env" || fail "enable-tunnel did not preserve explicit --tags"
run_academy_cli disable-tunnel --purge-state >/dev/null
grep -Fxq 'ACADEMY_TUNNEL_ENABLED=false' "$acad_state/tunnel.env" || fail "disable-tunnel did not set ACADEMY_TUNNEL_ENABLED=false"
[[ ! -e "$acad_state/tunnel-auth-key.txt" ]] || fail "disable-tunnel --purge-state did not remove tunnel-auth-key.txt"

pass "oscar-academy.sh init, install-agent/uninstall-agent, status, sessions, kick, tunnel & symlink refusal verified"

echo "PASS: All OSCAR Academy multi-tenant tests succeeded."
