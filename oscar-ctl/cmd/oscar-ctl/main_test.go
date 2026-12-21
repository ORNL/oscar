package main

import (
	"bytes"
	"encoding/json"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func TestCLIEndToEndM0Commands(t *testing.T) {
	// 1. version --json
	var out, errBuf bytes.Buffer
	if code := run([]string{"version", "--json"}, &out, &errBuf); code != 0 {
		t.Fatalf("version failed (%d): %s", code, errBuf.String())
	}
	var ver map[string]string
	if err := json.Unmarshal(out.Bytes(), &ver); err != nil {
		t.Fatalf("invalid version json: %v", err)
	}
	if ver["goVersion"] == "" {
		t.Fatal("expected goVersion in version output")
	}

	// 2. locales --json
	out.Reset()
	errBuf.Reset()
	if code := run([]string{"locales", "--json"}, &out, &errBuf); code != 0 {
		t.Fatalf("locales failed (%d): %s", code, errBuf.String())
	}
	var langs []map[string]string
	if err := json.Unmarshal(out.Bytes(), &langs); err != nil {
		t.Fatalf("invalid locales json: %v", err)
	}
	if len(langs) != 11 {
		t.Fatalf("expected 11 locales, got %d", len(langs))
	}

	// 3. tls-ensure -> tls-inspect round-trip
	tlsDir := filepath.Join(t.TempDir(), "tls")
	out.Reset()
	errBuf.Reset()
	if code := run([]string{"tls-ensure", "--dir", tlsDir, "--hostname", "oscar.local", "--san", "127.0.0.1", "--json"}, &out, &errBuf); code != 0 {
		t.Fatalf("tls-ensure failed (%d): %s", code, errBuf.String())
	}
	var created map[string]any
	if err := json.Unmarshal(out.Bytes(), &created); err != nil {
		t.Fatalf("invalid tls-ensure json: %v", err)
	}

	out.Reset()
	errBuf.Reset()
	if code := run([]string{"tls-inspect", "--dir", tlsDir, "--json"}, &out, &errBuf); code != 0 {
		t.Fatalf("tls-inspect failed (%d): %s", code, errBuf.String())
	}
	var inspected map[string]any
	if err := json.Unmarshal(out.Bytes(), &inspected); err != nil {
		t.Fatalf("invalid tls-inspect json: %v", err)
	}
	if inspected["spkiSha256Base64"] != created["spkiSha256Base64"] {
		t.Fatalf("SPKI mismatch between tls-ensure and tls-inspect")
	}
}

func TestCLIEndToEndM3ConsolidatedCommandsAndPowerShellFlags(t *testing.T) {
	dir := t.TempDir()
	_ = os.WriteFile(filepath.Join(dir, ".env"), []byte("OSCAR_VERSION=4.6.0\nOSCAR_HOSTNAME=oscar-gate.local\nOSCAR_HTTPS_PORT=443\nOSCAR_BACKUP_MODE=disabled\n"), 0o600)

	runOK := func(args ...string) string {
		t.Helper()
		var out, errBuf bytes.Buffer
		if code := run(args, &out, &errBuf); code != 0 {
			t.Fatalf("oscar-ctl %v failed (%d): %s", args, code, errBuf.String())
		}
		return out.String()
	}

	// PowerShell -PascalCase flag parity on UPS simulate & shutdown -DryRun
	upsOut := runOK("ups", "simulate", "-Dir", dir, "-State", "ON_BATTERY")
	if !strings.Contains(upsOut, `"status": "ON_BATTERY"`) {
		t.Fatalf("unexpected ups simulate output: %s", upsOut)
	}
	sdOut := runOK("ups", "shutdown", "-Dir", dir, "-DryRun")
	if !strings.Contains(sdOut, "CHECKPOINT;") {
		t.Fatalf("unexpected ups dry-run output: %s", sdOut)
	}

	// host-health snapshot & status
	hhOut := runOK("host-health", "snapshot", "--dir", dir)
	if !strings.Contains(hhOut, `"schemaVersion": 1`) {
		t.Fatalf("unexpected host-health output: %s", hhOut)
	}

	// host-admin status & process-once
	haOut := runOK("host-admin", "process-once", "--dir", dir)
	if !strings.Contains(haOut, `"processed": 0`) {
		t.Fatalf("unexpected host-admin process-once output: %s", haOut)
	}
	stOut := runOK("host-admin", "status", "--dir", dir)
	if !strings.Contains(stOut, `"agentActive": true`) {
		t.Fatalf("unexpected host-admin status output: %s", stOut)
	}

	// archive status & verify
	arOut := runOK("archive", "status", "--dir", dir)
	if !strings.Contains(arOut, `"generationCount": 0`) {
		t.Fatalf("unexpected archive status output: %s", arOut)
	}
	avOut := runOK("archive", "verify", "--dir", dir)
	if !strings.Contains(avOut, `"ok": true`) {
		t.Fatalf("unexpected archive verify output: %s", avOut)
	}

	// site-reference JSON with PowerShell -Format & -Destination parity
	srOut := runOK("site-reference", "-Dir", dir, "-Format", "json")
	if !strings.Contains(srOut, "https://oscar-gate.local/") {
		t.Fatalf("unexpected site-reference output: %s", srOut)
	}

	// update apply --dry-run
	updOut := runOK("update", "apply", "--dir", dir, "--version", "4.6.1", "--dry-run")
	if !strings.Contains(updOut, "4.6.0 -> 4.6.1") {
		t.Fatalf("unexpected update apply dry-run output: %s", updOut)
	}

	// macos render-lima-config & identify-nics
	limaOut := runOK("macos", "render-lima-config")
	if !strings.Contains(limaOut, "mounts: []") {
		t.Fatalf("unexpected lima config output: %s", limaOut)
	}
	_ = runOK("identify-nics")

	// Interactive menu REPL parser & exit
	var menuOut, menuErr bytes.Buffer
	rc := runInteractiveMenu(strings.NewReader("version --json\nexit\n"), &menuOut, &menuErr)
	if rc != 0 || !strings.Contains(menuOut.String(), `"goVersion"`) {
		t.Fatalf("interactive menu failed (rc=%d): out=%s err=%s", rc, menuOut.String(), menuErr.String())
	}
}
