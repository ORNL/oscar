package runtime

import (
	"os"
	"os/exec"
	"path/filepath"
	"reflect"
	"runtime"
	"strings"
	"testing"
	"time"
)

func TestWindowsRuntimeManifestLoadingAndValidation(t *testing.T) {
	tmp := t.TempDir()

	// 1. Missing manifest returns docker-desktop default without error
	m, err := LoadWindowsRuntimeManifest(filepath.Join(tmp, "missing.json"))
	if err != nil {
		t.Fatalf("missing manifest should not error: %v", err)
	}
	if m.ManifestPresent || m.Runtime != BackendDockerDesktop || m.WSLDistro != DefaultWSLDistroName {
		t.Fatalf("unexpected default manifest: %+v", m)
	}

	// 2. Valid wsl-native manifest with custom distro & ownerSid
	validPath := filepath.Join(tmp, "runtime.json")
	validJSON := `{
  "schemaVersion": 1,
  "runtime": "wsl-native",
  "wslDistro": "OSCAR-Custom-01",
  "installDir": "C:\\OSCAR\\oscar-4.6.0",
  "ownerSid": "S-1-5-21-123456789-1000",
  "updatedAtUtc": "2026-12-21T22:00:00Z"
}`
	if err := os.WriteFile(validPath, []byte(validJSON), 0o600); err != nil {
		t.Fatal(err)
	}
	m, err = LoadWindowsRuntimeManifest(validPath)
	if err != nil {
		t.Fatalf("valid manifest failed: %v", err)
	}
	if !m.ManifestPresent || m.Runtime != BackendWSLDistro || m.WSLDistro != "OSCAR-Custom-01" || m.OwnerSID != "S-1-5-21-123456789-1000" {
		t.Fatalf("unexpected parsed manifest: %+v", m)
	}

	// NewRunnerWithManifest picks up runtime & custom WSL distro
	relDir := filepath.Join(tmp, "rel")
	if err := os.MkdirAll(relDir, 0o755); err != nil {
		t.Fatal(err)
	}
	r, err := NewRunnerWithManifest(relDir, "auto", validPath)
	if err != nil {
		t.Fatal(err)
	}
	if r.Backend != BackendWSLDistro || r.WSLDistro != "OSCAR-Custom-01" {
		t.Fatalf("NewRunnerWithManifest did not honor runtime.json: backend=%q distro=%q", r.Backend, r.WSLDistro)
	}

	// 3. Invalid schemaVersion, invalid runtime, invalid distro, invalid ownerSid, symlink, oversized
	badCases := map[string]string{
		"bad-schema.json":  `{"schemaVersion":2,"runtime":"wsl-native"}`,
		"bad-runtime.json": `{"schemaVersion":1,"runtime":"podman"}`,
		"bad-distro.json":  `{"schemaVersion":1,"runtime":"wsl-native","wslDistro":"../evil;id"}`,
		"bad-sid.json":     `{"schemaVersion":1,"runtime":"wsl-native","ownerSid":"NOT-A-SID"}`,
		"empty.json":       `   `,
	}
	for name, body := range badCases {
		p := filepath.Join(tmp, name)
		_ = os.WriteFile(p, []byte(body), 0o600)
		if _, err := LoadWindowsRuntimeManifest(p); err == nil {
			t.Fatalf("expected %s to fail validation", name)
		}
	}

	if runtime.GOOS != "windows" {
		linkPath := filepath.Join(tmp, "link-runtime.json")
		if err := os.Symlink(validPath, linkPath); err == nil {
			if _, err := LoadWindowsRuntimeManifest(linkPath); err == nil {
				t.Fatal("expected symlinked runtime.json to be rejected")
			}
		}
	}
	bigPath := filepath.Join(tmp, "big.json")
	_ = os.WriteFile(bigPath, []byte(strings.Repeat(" ", 70000)), 0o600)
	if _, err := LoadWindowsRuntimeManifest(bigPath); err == nil {
		t.Fatal("expected oversized runtime.json (>64 KiB) to be rejected")
	}
}

func TestWSLPathAndComposeEnvOverrides(t *testing.T) {
	// Path conversion edge cases matching Convert-WindowsPathToWslPath
	if got := WindowsToWSLPath(`C:`); got != "/mnt/c" {
		t.Fatalf("C: -> %q", got)
	}
	if got := WindowsToWSLPath(`D:\OSCAR\oscar-storage\archive`); got != "/mnt/d/OSCAR/oscar-storage/archive" {
		t.Fatalf("D: path -> %q", got)
	}
	if got := WindowsToWSLPath(`/srv/oscar`); got != "/srv/oscar" {
		t.Fatalf("unix path -> %q", got)
	}

	// ConvertDockerArgsForWsl matching Convert-DockerArgsForWsl
	rawArgs := []string{
		"compose", "--project-name", "oscar",
		"-f", `C:\OSCAR\rel\compose.yaml`,
		"--env-file", `C:\OSCAR\rel\.env`,
		"--project-directory=C:\\OSCAR\\rel",
		"-v", `D:\data\archive:/var/lib/oscar/archive:ro`,
		"--volume=C:\\certs:/tls:ro",
		"up", "-d",
	}
	gotArgs := ConvertDockerArgsForWsl(rawArgs)
	wantArgs := []string{
		"compose", "--project-name", "oscar",
		"-f", "/mnt/c/OSCAR/rel/compose.yaml",
		"--env-file", "/mnt/c/OSCAR/rel/.env",
		"--project-directory=/mnt/c/OSCAR/rel",
		"-v", "/mnt/d/data/archive:/var/lib/oscar/archive:ro",
		"--volume=/mnt/c/certs:/tls:ro",
		"up", "-d",
	}
	if !reflect.DeepEqual(gotArgs, wantArgs) {
		t.Fatalf("ConvertDockerArgsForWsl mismatch:\ngot:  %#v\nwant: %#v", gotArgs, wantArgs)
	}

	// load -i / save -o / build positional translation
	if g := ConvertDockerArgsForWsl([]string{"load", "-i", `C:\images\oscar.tar`}); g[2] != "/mnt/c/images/oscar.tar" {
		t.Fatalf("docker load -i translation failed: %#v", g)
	}
	if g := ConvertDockerArgsForWsl([]string{"build", `C:\src\ctx`}); g[1] != "/mnt/c/src/ctx" {
		t.Fatalf("docker build translation failed: %#v", g)
	}

	// WSLComposeEnvOverrides reads .env, translates Windows paths & known backslash keys, merges sorted caller overrides
	tmp := t.TempDir()
	relDir := filepath.Join(tmp, "oscar-4.6.0")
	_ = os.MkdirAll(relDir, 0o755)
	envFile := filepath.Join(relDir, ".env")
	_ = os.WriteFile(envFile, []byte(strings.Join([]string{
		"# site env",
		`OSCAR_VERSION=4.6.0`,
		`OSCAR_ARCHIVE_DIR=D:\OSCAR-Data\archive`,
		`OSCAR_BACKUP_DIR="E:\OSCAR Backups\single"`,
		`OSCAR_TLS_DIR=.\tls`,
		`OSCAR_HOSTNAME=portal.local`,
	}, "\n")+"\n"), 0o600)

	overrides := WSLComposeEnvOverrides(
		[]string{"compose", "--env-file", envFile, "up", "-d"},
		map[string]string{
			"OSCAR_WEBAUTHN_RP_ID": "site.example.org",
			"TUNNEL_AUTH_KEY_FILE": `C:\OSCAR\oscar-storage\remote-access\tunnel-auth-key.txt`,
			"UNRELATED_HOST_VAR":   "ignored",
		},
	)
	wantOv := []string{
		"OSCAR_ARCHIVE_DIR=/mnt/d/OSCAR-Data/archive",
		"OSCAR_BACKUP_DIR=/mnt/e/OSCAR Backups/single",
		"OSCAR_TLS_DIR=./tls",
		"OSCAR_WEBAUTHN_RP_ID=site.example.org",
		"TUNNEL_AUTH_KEY_FILE=/mnt/c/OSCAR/oscar-storage/remote-access/tunnel-auth-key.txt",
	}
	if !reflect.DeepEqual(overrides, wantOv) {
		t.Fatalf("WSLComposeEnvOverrides mismatch:\ngot:  %#v\nwant: %#v", overrides, wantOv)
	}

	// Verify Runner.BuildComposeInvocation wraps with wsl.exe ... -- env <overrides...> docker compose ...
	r, err := NewRunner(relDir, BackendWSLDistro)
	if err != nil {
		t.Fatal(err)
	}
	r.WSLDistro = "OSCAR-Test"
	bin, fullArgs, _ := r.BuildComposeInvocation(nil, "ps")
	if bin != "wsl.exe" {
		t.Fatalf("expected wsl.exe, got %q", bin)
	}
	joined := strings.Join(fullArgs, " ")
	if !strings.Contains(joined, "-d OSCAR-Test -u root -- env OSCAR_ARCHIVE_DIR=/mnt/d/OSCAR-Data/archive") ||
		!strings.Contains(joined, "OSCAR_TLS_DIR=./tls docker compose") {
		t.Fatalf("unexpected WSL BuildComposeInvocation args: %s", joined)
	}
}

func TestTunnelComposeOverlayParity(t *testing.T) {
	tmp := t.TempDir()
	relDir := filepath.Join(tmp, "oscar-4.6.0")
	remoteDir := filepath.Join(tmp, "oscar-storage", "remote-access")
	_ = os.MkdirAll(relDir, 0o755)
	_ = os.MkdirAll(remoteDir, 0o755)
	_ = os.WriteFile(filepath.Join(relDir, "compose.yaml"), []byte("services: {}\n"), 0o644)
	_ = os.WriteFile(filepath.Join(relDir, "compose.tunnel.yaml"), []byte("services: {tunnel: {}}\n"), 0o644)
	_ = os.WriteFile(filepath.Join(relDir, ".env"), []byte("OSCAR_VERSION=4.6.0\n"), 0o600)
	_ = os.WriteFile(filepath.Join(remoteDir, "tunnel.env"), []byte("TUNNEL_ENABLED=true\nTUNNEL_DOMAIN=portal.example.org\nTUNNEL_SERVICE=oscar-gate-01\n"), 0o600)

	r, err := NewRunner(relDir, BackendNativeDocker)
	if err != nil {
		t.Fatal(err)
	}

	// 1. Implicit `up -d` attaches compose.tunnel.yaml, sets OSCAR_WEBAUTHN_RP_ID + TUNNEL_*, and appends core services
	bin, args, env := r.BuildComposeInvocation(nil, "up", "-d")
	if bin != "docker" {
		t.Fatalf("bin=%q", bin)
	}
	joined := strings.Join(args, " ")
	if !strings.Contains(joined, "compose.tunnel.yaml") {
		t.Fatalf("expected compose.tunnel.yaml attached on implicit up: %s", joined)
	}
	if !strings.HasSuffix(joined, "up -d postgres oscar gateway") {
		t.Fatalf("expected core services appended on implicit up: %s", joined)
	}
	envJoined := strings.Join(env, "\n")
	for _, want := range []string{
		"OSCAR_WEBAUTHN_RP_ID=portal.example.org",
		"TUNNEL_DOMAIN=portal.example.org",
		"TUNNEL_SERVICE=oscar-gate-01",
		"TUNNEL_LOGIN_URL=https://vpn.portal.example.org",
	} {
		if !strings.Contains(envJoined, want) {
			t.Fatalf("missing %q in compose env", want)
		}
	}

	// 2. Explicit service `up -d --force-recreate gateway` attaches compose.tunnel.yaml WITHOUT appending extra services
	_, args2, _ := r.BuildComposeInvocation(nil, "up", "-d", "--force-recreate", "gateway")
	j2 := strings.Join(args2, " ")
	if !strings.Contains(j2, "compose.tunnel.yaml") || strings.Contains(j2, "postgres oscar gateway") {
		t.Fatalf("unexpected explicit-service up args: %s", j2)
	}

	// 3. Non-up commands (`ps`) still set OSCAR_WEBAUTHN_RP_ID but do NOT attach compose.tunnel.yaml
	_, args3, env3 := r.BuildComposeInvocation(nil, "ps")
	if strings.Contains(strings.Join(args3, " "), "compose.tunnel.yaml") {
		t.Fatalf("compose.tunnel.yaml should not attach on ps: %v", args3)
	}
	if !strings.Contains(strings.Join(env3, "\n"), "OSCAR_WEBAUTHN_RP_ID=portal.example.org") {
		t.Fatalf("expected OSCAR_WEBAUTHN_RP_ID on ps")
	}

	// 4. Sandbox compose never triggers tunnel overlay
	_, args4, _ := r.BuildComposeInvocation([]string{"compose.sandbox.yaml"}, "up", "-d")
	if strings.Contains(strings.Join(args4, " "), "compose.tunnel.yaml") {
		t.Fatalf("sandbox compose should never attach compose.tunnel.yaml: %v", args4)
	}
}

func TestStorageLockOSFlockAndSymlinkRejection(t *testing.T) {
	tmp := t.TempDir()
	lockDir := filepath.Join(tmp, "locks")
	depID := "11111111-2222-4333-8444-555555555555"

	// Invalid UUID rejected
	if _, err := AcquireStorageLock(lockDir, "../bad-id", 100*time.Millisecond); err == nil {
		t.Fatal("expected invalid deployment UUID to fail")
	}

	// Acquire, verify contention, verify persistent lock file after release
	lk, err := AcquireStorageLock(lockDir, depID, 500*time.Millisecond)
	if err != nil {
		t.Fatalf("AcquireStorageLock failed: %v", err)
	}
	if _, err := AcquireStorageLock(lockDir, depID, 150*time.Millisecond); err == nil {
		t.Fatal("expected second AcquireStorageLock to contend while held")
	}
	if !IsStorageLockHeld(lockDir, depID) {
		t.Fatal("expected IsStorageLockHeld=true while held")
	}
	// On Linux, also verify interop with host `flock` binary (used by oscar-storage.sh)
	if runtime.GOOS == "linux" {
		if _, err := exec.LookPath("flock"); err == nil {
			if err := exec.Command("flock", "-n", lk.Path, "true").Run(); err == nil {
				t.Fatal("expected external `flock -n` to observe Go StorageLock exclusion")
			}
		}
	}
	lk.Release()

	if IsStorageLockHeld(lockDir, depID) {
		t.Fatal("expected IsStorageLockHeld=false after Release")
	}
	if _, err := os.Stat(lk.Path); err != nil {
		t.Fatalf("lock file should remain in place after Release for flock coordination: %v", err)
	}

	// Symlinked lock file rejected fail-closed
	if runtime.GOOS != "windows" {
		sentinel := filepath.Join(tmp, "sentinel")
		_ = os.WriteFile(sentinel, []byte("ok"), 0o600)
		symDep := "aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee"
		_ = os.Symlink(sentinel, filepath.Join(lockDir, symDep+".lock"))
		if _, err := AcquireStorageLock(lockDir, symDep, 100*time.Millisecond); err == nil {
			t.Fatal("expected symlinked lock file to fail closed")
		}
	}
}

func TestSafeIORejectsSymlinksAndOversizedFiles(t *testing.T) {
	tmp := t.TempDir()
	f := filepath.Join(tmp, "ok.txt")
	_ = os.WriteFile(f, []byte("hello world"), 0o600)

	if data, err := ReadRegularFileBounded(f, 64); err != nil || string(data) != "hello world" {
		t.Fatalf("ReadRegularFileBounded failed: data=%q err=%v", string(data), err)
	}
	if _, err := ReadRegularFileBounded(f, 5); err == nil {
		t.Fatal("expected oversized file to be rejected")
	}

	if runtime.GOOS != "windows" {
		link := filepath.Join(tmp, "link.txt")
		_ = os.Symlink(f, link)
		if _, err := ReadRegularFileBounded(link, 64); err == nil {
			t.Fatal("expected symlink to be rejected by ReadRegularFileBounded")
		}
		if err := AtomicWriteFile(link, []byte("evil"), 0o600); err == nil {
			t.Fatal("expected AtomicWriteFile to reject symlink destination")
		}
		outDir := filepath.Join(tmp, "outside")
		_ = os.MkdirAll(outDir, 0o755)
		linkDir := filepath.Join(tmp, "linkdir")
		_ = os.Symlink(outDir, linkDir)
		if err := AtomicWriteFile(filepath.Join(linkDir, "x.json"), []byte("evil"), 0o600); err == nil {
			t.Fatal("expected AtomicWriteFile to reject symlinked parent directory")
		}
	}
}
