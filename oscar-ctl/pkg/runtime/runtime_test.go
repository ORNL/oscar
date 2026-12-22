package runtime

import (
	"context"
	"io"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

func TestEnvFileRoundTripAndAtomicSave(t *testing.T) {
	tmp := t.TempDir()
	envPath := filepath.Join(tmp, ".env")
	if err := os.WriteFile(envPath, []byte("# header\nOSCAR_VERSION=4.5.20\nOSCAR_HOSTNAME=oscar.local\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	ef, err := LoadEnvFile(envPath)
	if err != nil {
		t.Fatal(err)
	}
	if got := ef.Get("OSCAR_VERSION", ""); got != "4.5.20" {
		t.Fatalf("got %q", got)
	}
	if err := ef.Set("OSCAR_HOSTNAME", "gate01.local"); err != nil {
		t.Fatal(err)
	}
	if err := ef.Set("OSCAR_NEW_KEY", "hello"); err != nil {
		t.Fatal(err)
	}
	if err := ef.Set("BAD_NEWLINE", "a\nb"); err == nil {
		t.Fatal("expected newline injection rejection")
	}
	if err := ef.SaveAtomic(); err != nil {
		t.Fatal(err)
	}
	ef2, err := LoadEnvFile(envPath)
	if err != nil {
		t.Fatal(err)
	}
	if ef2.Get("OSCAR_HOSTNAME", "") != "gate01.local" || ef2.Get("OSCAR_NEW_KEY", "") != "hello" {
		t.Fatalf("unexpected round-trip env values")
	}
}

func TestResolvePhysicalReleaseDirRejectsSymlink(t *testing.T) {
	tmp := t.TempDir()
	realDir := filepath.Join(tmp, "real")
	linkDir := filepath.Join(tmp, "link")
	if err := os.MkdirAll(realDir, 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink(realDir, linkDir); err != nil {
		t.Fatal(err)
	}
	if _, err := ResolvePhysicalReleaseDir(linkDir); err == nil {
		t.Fatal("expected symlinked release dir to be rejected")
	}
	got, err := ResolvePhysicalReleaseDir(realDir)
	if err != nil || !strings.HasSuffix(got, "real") {
		t.Fatalf("unexpected real dir resolution: %q err=%v", got, err)
	}
}

func TestRunnerWSLAndLimaWrappingAndStdinDetachment(t *testing.T) {
	tmp := t.TempDir()
	r, err := NewRunner(tmp, BackendWSLDistro)
	if err != nil {
		t.Fatal(err)
	}
	var gotBin string
	var gotArgs []string
	var gotStdin io.Reader
	r.ExecOverride = func(_ context.Context, name string, args []string, stdin io.Reader) (string, string, int, error) {
		gotBin = name
		gotArgs = args
		gotStdin = stdin
		return "ok", "", 0, nil
	}
	if _, _, err := r.ComposeExec(context.Background(), "postgres", nil, "psql", "-c", "CHECKPOINT;"); err != nil {
		t.Fatal(err)
	}
	if gotBin != "wsl.exe" || gotStdin != nil {
		t.Fatalf("expected wsl.exe with nil stdin, got bin=%q stdin=%v", gotBin, gotStdin)
	}
	joined := strings.Join(gotArgs, " ")
	if !strings.Contains(joined, "-d OSCAR-Linux -u root -- docker compose") || !strings.Contains(joined, "exec -T postgres psql -c CHECKPOINT;") {
		t.Fatalf("unexpected wrapped args: %s", joined)
	}

	if got := WindowsToWSLPath(`C:\OSCAR\release`); got != "/mnt/c/OSCAR/release" {
		t.Fatalf("WindowsToWSLPath=%q", got)
	}
}

func TestDeployLockExclusiveAndStaleRecovery(t *testing.T) {
	tmp := t.TempDir()
	l1, err := AcquireDeployLock(tmp, "storage", 500*time.Millisecond)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := AcquireDeployLock(tmp, "storage", 200*time.Millisecond); err == nil {
		t.Fatal("expected contention failure while lock is held")
	}
	l1.Release()

	// Write a stale lock for dead PID 99999999 and verify recovery
	if err := os.WriteFile(filepath.Join(tmp, "storage.lock"), []byte("99999999\n2020-01-01T00:00:00Z\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	l2, err := AcquireDeployLock(tmp, "storage", 500*time.Millisecond)
	if err != nil {
		t.Fatalf("expected stale lock recovery, got: %v", err)
	}
	l2.Release()
}

func TestSanitizedComposeEnvStripsHijackVars(t *testing.T) {
	in := []string{
		"PATH=/usr/bin:/bin",
		"HOME=/root",
		"DOCKER_HOST=unix:///var/run/docker.sock",
		"COMPOSE_FILE=/tmp/evil.yaml",
		"COMPOSE_PROJECT_NAME=hijack",
		"COMPOSE_ENV_FILES=/tmp/evil.env",
		"COMPOSE_PROFILES=debug",
		"OSCAR_VERSION=0.0.1",
		"OSCAR_HTTPS_PORT=9999",
		"OSCAR_ARCHIVE_DIR=/tmp/evil",
		"TUNNEL_DOMAIN=evil.example",
		"TUNNEL_SERVICE=evil",
		"TUNNEL_LOGIN_URL=https://evil.example",
		"TUNNEL_AUTH_KEY_FILE=/tmp/evil.key",
		"TUNNEL_STATE_DIR=/tmp/evil-state",
	}
	got := sanitizedComposeEnv(in)
	joined := strings.Join(got, "\n")
	for _, keep := range []string{"PATH=/usr/bin:/bin", "HOME=/root", "DOCKER_HOST=unix:///var/run/docker.sock"} {
		if !strings.Contains(joined, keep) {
			t.Fatalf("sanitizedComposeEnv dropped safe var %q: %v", keep, got)
		}
	}
	for _, strip := range []string{"COMPOSE_FILE=", "COMPOSE_PROJECT_NAME=", "COMPOSE_ENV_FILES=", "COMPOSE_PROFILES=", "OSCAR_VERSION=", "OSCAR_HTTPS_PORT=", "OSCAR_ARCHIVE_DIR=", "TUNNEL_DOMAIN=", "TUNNEL_AUTH_KEY_FILE="} {
		if strings.Contains(joined, strip) {
			t.Fatalf("sanitizedComposeEnv failed to strip hijack var %q: %v", strip, got)
		}
	}
}

func TestWrapCommandUsesEffectiveWSLDistroWhenUnset(t *testing.T) {
	tmp := t.TempDir()
	r := &Runner{
		ReleaseDir: tmp,
		Backend:    BackendWSLDistro,
		WSLDistro:  "", // unset: must default to DefaultWSLDistroName via effectiveWSLDistro()
	}
	var gotBin string
	var gotArgs []string
	r.ExecOverride = func(_ context.Context, name string, args []string, _ io.Reader) (string, string, int, error) {
		gotBin = name
		gotArgs = append([]string(nil), args...)
		return "", "", 0, nil
	}
	if _, _, err := r.RunDocker(context.Background(), nil, "ps", "-q"); err != nil {
		t.Fatalf("RunDocker: %v", err)
	}
	if gotBin != "wsl.exe" {
		t.Fatalf("expected wsl.exe, got %q", gotBin)
	}
	if len(gotArgs) < 6 || gotArgs[0] != "-d" || gotArgs[1] != DefaultWSLDistroName {
		t.Fatalf("expected -d %s in wrapped WSL args, got %v", DefaultWSLDistroName, gotArgs)
	}
}
