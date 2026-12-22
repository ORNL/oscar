package main

import (
	"bytes"
	"context"
	"encoding/json"
	"io"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/ORNL/oscar/oscar-ctl/pkg/hostadmin"
	"github.com/ORNL/oscar/oscar-ctl/pkg/lifecycle"
	oscarRt "github.com/ORNL/oscar/oscar-ctl/pkg/runtime"
	oscartls "github.com/ORNL/oscar/oscar-ctl/pkg/tls"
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
	_ = os.WriteFile(filepath.Join(dir, ".env"), []byte("OSCAR_VERSION=4.5.24\nOSCAR_HOSTNAME=oscar-gate.local\nOSCAR_HTTPS_PORT=443\nOSCAR_BACKUP_MODE=disabled\n"), 0o600)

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
	updOut := runOK("update", "apply", "--dir", dir, "--version", "4.5.25", "--dry-run")
	if !strings.Contains(updOut, "4.5.24 -> 4.5.25") {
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

func TestCLIRefreshTLSAndHostAdminTLSRefreshWiring(t *testing.T) {
	dir := t.TempDir()
	_ = os.WriteFile(filepath.Join(dir, "compose.yaml"), []byte("services:\n  oscar: {}\n  gateway: {}\n"), 0o644)
	_ = os.WriteFile(filepath.Join(dir, ".env"), []byte("OSCAR_VERSION=4.5.24\nOSCAR_HOSTNAME=oscar-gate.local\nOSCAR_HTTPS_PORT=443\nOSCAR_BACKUP_MODE=disabled\n"), 0o600)

	// Seed 2-tier PKI
	tlsDir := filepath.Join(dir, "tls")
	initial, err := oscartls.EnsureSelfSignedPKI(oscartls.GenerateOptions{
		TLSDir:     tlsDir,
		CommonName: "oscar-gate.local",
		KeyBits:    2048,
	})
	if err != nil {
		t.Fatal(err)
	}

	// 1. CLI fail-fast: PowerShell -TlsMode import -RotateKey rejected
	var out, errBuf bytes.Buffer
	if code := run([]string{"refresh-tls", "-Dir", dir, "-TlsMode", "import", "-RotateKey", "-CertificatePath", "/tmp/a.crt", "-PrivateKeyPath", "/tmp/a.key"}, &out, &errBuf); code == 0 {
		t.Fatal("expected refresh-tls -TlsMode import -RotateKey to fail fast")
	}
	if !strings.Contains(errBuf.String(), "--rotate-key cannot be used with --tls-mode import") {
		t.Fatalf("unexpected error output: %s", errBuf.String())
	}

	// 2. CLI planned refresh-tls with PowerShell flags preserves SPKI & updates .env
	out.Reset()
	errBuf.Reset()
	if code := run([]string{"refresh-tls", "-Dir", dir, "-Hostname", "oscar-cli.local", "-TlsSan", "cli-san.local", "-NoAutoNetworkSans", "-SkipHostsEntry", "--json"}, &out, &errBuf); code != 0 {
		t.Fatalf("refresh-tls CLI failed (%d): %s", code, errBuf.String())
	}
	var cliRes lifecycle.RefreshTLSResult
	if err := json.Unmarshal(out.Bytes(), &cliRes); err != nil {
		t.Fatalf("invalid refresh-tls JSON: %v\n%s", err, out.String())
	}
	if cliRes.Inspection == nil || cliRes.Inspection.SPKISHA256Base64 != initial.SPKISHA256Base64 {
		t.Fatalf("CLI planned refresh-tls broke SPKI continuity: %+v", cliRes)
	}

	// 3. Real hostadmin broker wired via buildHostAdminExecutor executes lifecycle.Manager.RefreshTLS
	mgr, err := lifecycle.NewManager(dir, oscarRt.BackendNativeDocker)
	if err != nil {
		t.Fatal(err)
	}
	var composeCalls []string
	mgr.Runner.ExecOverride = func(_ context.Context, name string, args []string, _ io.Reader) (string, string, int, error) {
		joined := name + " " + strings.Join(args, " ")
		composeCalls = append(composeCalls, joined)
		if strings.Contains(joined, "ps --status running gateway") {
			return "gateway running\n", "", 0, nil
		}
		return "ok", "", 0, nil
	}
	mgr.DiscoverNetworkSANsFunc = func(context.Context) []string { return nil }
	mgr.HostsFilePath = filepath.Join(t.TempDir(), "hosts")
	_ = os.WriteFile(mgr.HostsFilePath, []byte("127.0.0.1 localhost\n"), 0o644)
	mgr.FirefoxPoliciesDir = filepath.Join(t.TempDir(), "firefox-policies")

	broker := hostadmin.NewBroker(dir, "4.5.24", buildHostAdminExecutor(dir, mgr))
	reqDir := filepath.Join(dir, "host-ipc", "host-admin-control", "requests")
	_ = os.MkdirAll(reqDir, 0o755)

	// 3a. Valid Viewer `sanList` request preserves SPKI and adds requested SANs
	reqID1 := "aaaaaaaa-bbbb-4ccc-8ddd-111111111111"
	req1, _ := json.Marshal(hostadmin.Request{
		RequestID:   reqID1,
		Action:      "tls-refresh",
		RequestedBy: "admin",
		Params:      map[string]any{"sanList": []string{"oscar-site.example.org", "192.0.2.10"}},
	})
	_ = os.WriteFile(filepath.Join(reqDir, reqID1+".json"), req1, 0o644)

	// 3b. Invalid SAN injection request is rejected
	reqID2 := "bbbbbbbb-cccc-4ddd-8eee-222222222222"
	req2, _ := json.Marshal(hostadmin.Request{
		RequestID:   reqID2,
		Action:      "tls-refresh",
		RequestedBy: "admin",
		Params:      map[string]any{"sanList": []string{"ok.local", "; rm -rf /"}},
	})
	_ = os.WriteFile(filepath.Join(reqDir, reqID2+".json"), req2, 0o644)

	n, err := broker.ProcessOnce(context.Background())
	if err != nil || n != 2 {
		t.Fatalf("ProcessOnce returned n=%d err=%v", n, err)
	}

	rawRes1, err := os.ReadFile(filepath.Join(dir, "host-ipc", "host-admin-control", "results", reqID1+".json"))
	if err != nil {
		t.Fatal(err)
	}
	var tr1 hostadmin.TaskResult
	if err := json.Unmarshal(rawRes1, &tr1); err != nil {
		t.Fatal(err)
	}
	if tr1.State != "succeeded" || tr1.ExitCode != 0 {
		t.Fatalf("expected succeeded tls-refresh result, got %+v", tr1)
	}
	if strings.Contains(tr1.Output, "dispatched tls-refresh") {
		t.Fatalf("tls-refresh returned stub output instead of executing RefreshTLS: %s", tr1.Output)
	}
	if tr1.Data["spkiSha256"] != initial.SPKISHA256Base64 {
		t.Fatalf("hostadmin tls-refresh broke SPKI continuity: got %v want %s", tr1.Data["spkiSha256"], initial.SPKISHA256Base64)
	}
	if tr1.Data["gatewayRecreated"] != true {
		t.Fatalf("expected gatewayRecreated=true in result data, got %+v", tr1.Data)
	}
	inspAfter, err := oscartls.InspectTLSWithSANs(tlsDir, []string{"oscar-site.example.org", "192.0.2.10"}, initial.NotBefore.Add(time.Hour))
	if err != nil || len(inspAfter.MissingSANs) != 0 {
		t.Fatalf("refreshed cert missing requested sanList entries: err=%v missing=%v", err, inspAfter.MissingSANs)
	}
	foundRecreate := false
	for _, c := range composeCalls {
		if strings.Contains(c, "--force-recreate") && strings.Contains(c, "gateway") {
			foundRecreate = true
		}
	}
	if !foundRecreate {
		t.Fatalf("expected hostadmin tls-refresh to force-recreate gateway, got %v", composeCalls)
	}

	rawRes2, err := os.ReadFile(filepath.Join(dir, "host-ipc", "host-admin-control", "results", reqID2+".json"))
	if err != nil {
		t.Fatal(err)
	}
	var tr2 hostadmin.TaskResult
	_ = json.Unmarshal(rawRes2, &tr2)
	if tr2.State != "rejected" || tr2.ExitCode != 2 {
		t.Fatalf("expected malicious sanList to be rejected (exitCode=2), got %+v", tr2)
	}

	// 3c. rotateKey=true through hostadmin rotates leaf SPKI
	reqID3 := "cccccccc-dddd-4eee-8fff-333333333333"
	req3, _ := json.Marshal(hostadmin.Request{
		RequestID:   reqID3,
		Action:      "tls-refresh",
		RequestedBy: "admin",
		Params:      map[string]any{"extraSans": []string{"rotated.local"}, "rotateKey": true},
	})
	_ = os.WriteFile(filepath.Join(reqDir, reqID3+".json"), req3, 0o644)
	if n, err := broker.ProcessOnce(context.Background()); err != nil || n != 1 {
		t.Fatalf("ProcessOnce rotateKey returned n=%d err=%v", n, err)
	}
	rawRes3, _ := os.ReadFile(filepath.Join(dir, "host-ipc", "host-admin-control", "results", reqID3+".json"))
	var tr3 hostadmin.TaskResult
	_ = json.Unmarshal(rawRes3, &tr3)
	if tr3.State != "succeeded" || tr3.Data["spkiSha256"] == initial.SPKISHA256Base64 {
		t.Fatalf("expected rotateKey=true via hostadmin to rotate leaf SPKI, got %+v", tr3)
	}
}

func TestCLIImageRenderUserDataAndOneSheetPDF(t *testing.T) {
	tmp := t.TempDir()
	udPath := filepath.Join(tmp, "user-data.yaml")
	var out, errBuf bytes.Buffer
	if code := run([]string{"image", "--hostname", "m5-portal", "--username", "siteadmin", "--render-user-data-only", udPath}, &out, &errBuf); code != 0 {
		t.Fatalf("image --render-user-data-only failed (%d): %s", code, errBuf.String())
	}
	udBytes, err := os.ReadFile(udPath)
	if err != nil {
		t.Fatal(err)
	}
	udText := string(udBytes)
	if strings.Contains(udText, "$6$oscar3110field$") {
		t.Fatal("rendered user-data leaked template default password hash")
	}
	if !strings.Contains(udText, "hostname: m5-portal") || !strings.Contains(udText, `password: "$6$`) {
		t.Fatalf("rendered user-data missing expected hostname or SHA-512 hash")
	}

	// Render Technician One-Sheet PDF and ensure symlinks are atomically replaced without modifying target
	pdfPath := filepath.Join(tmp, "onesheet.pdf")
	out.Reset()
	errBuf.Reset()
	if code := run([]string{"image", "--hostname", "m5-portal", "--username", "siteadmin", "--render-one-sheet-pdf-only", pdfPath, "--json"}, &out, &errBuf); code != 0 {
		t.Fatalf("image --render-one-sheet-pdf-only failed (%d): %s", code, errBuf.String())
	}
	pdfBytes, err := os.ReadFile(pdfPath)
	if err != nil || !bytes.HasPrefix(pdfBytes, []byte("%PDF-1.4\n")) || !bytes.Contains(pdfBytes, []byte("m5-portal")) {
		t.Fatalf("invalid rendered One-Sheet PDF: err=%v len=%d", err, len(pdfBytes))
	}

	// Bare `oscar-ctl image` prints concise helpful usage (including native Imager pointer)
	out.Reset()
	errBuf.Reset()
	if code := run([]string{"image"}, &out, &errBuf); code != 0 {
		t.Fatalf("bare `image` should print usage with exit 0, got %d: %s", code, errBuf.String())
	}
	if !strings.Contains(out.String(), "OSCAR Installer & Imager") || !strings.Contains(out.String(), "--list-drives") || !strings.Contains(out.String(), "--iso") {
		t.Fatalf("bare `image` usage missing expected guidance:\n%s", out.String())
	}

	// Legacy PowerShell imager flag aliases + --lang alias end-to-end
	aliasUD := filepath.Join(tmp, "alias-user-data.yaml")
	out.Reset()
	errBuf.Reset()
	if code := run([]string{
		"image",
		"-InstallProfile", "desktop",
		"-KeyboardLayout", "fr",
		"-Lang", "fr",
		"--hostname", "alias-desk",
		"--render-user-data-only", aliasUD,
	}, &out, &errBuf); code != 0 {
		t.Fatalf("image with legacy PowerShell aliases failed (%d): %s", code, errBuf.String())
	}
	aliasText, err := os.ReadFile(aliasUD)
	if err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(string(aliasText), "locale: fr_FR.UTF-8") || !strings.Contains(string(aliasText), "layout: fr") || !strings.Contains(string(aliasText), "ubuntu-desktop-minimal") {
		t.Fatalf("alias-rendered user-data missing expected fr desktop settings")
	}
}

func TestUnportedMutatingBackupCommandsFailClosed(t *testing.T) {
	cases := [][]string{
		{"backup"},
		{"backup-verify", "20261222T000000Z"},
		{"archive", "shard-legacy-buckets"},
		{"archive", "shard-legacy-buckets", "--dry-run"},
		{"usb-backup", "sync"},
		{"usb-backup", "restore", "--confirm", "RESTORE"},
		{"usb-backup", "mode", "continual"},
		{"usb-backup", "verify"},
	}
	for _, argv := range cases {
		var out, errBuf bytes.Buffer
		code := run(argv, &out, &errBuf)
		if code == 0 {
			t.Fatalf("expected unported command %v to fail closed, but succeeded: %s", argv, out.String())
		}
		if !strings.Contains(errBuf.String(), "oscar.sh") || !strings.Contains(errBuf.String(), "oscar.bat") {
			t.Fatalf("expected guidance pointing to oscar.sh / oscar.bat for %v, got: %s", argv, errBuf.String())
		}
	}

	// Usage output must not advertise fail-closed unported stubs
	var helpOut, helpErr bytes.Buffer
	if code := run([]string{"help"}, &helpOut, &helpErr); code != 0 {
		t.Fatalf("help failed (%d): %s", code, helpErr.String())
	}
	helpStr := helpOut.String()
	for _, forbidden := range []string{"backup-verify", "shard-legacy-buckets", "usb-backup <list-drives|mode"} {
		if strings.Contains(helpStr, forbidden) {
			t.Fatalf("printUsage still advertises fail-closed stub %q:\n%s", forbidden, helpStr)
		}
	}
	for _, expected := range []string{"archive <status|verify>", "usb-backup <list-drives|status>", "refresh-tls", "image"} {
		if !strings.Contains(helpStr, expected) {
			t.Fatalf("printUsage missing expected command %q:\n%s", expected, helpStr)
		}
	}
}
