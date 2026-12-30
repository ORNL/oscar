package main

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/hex"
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

func TestCLIInteractiveMenuREPL(t *testing.T) {
	// Interactive menu REPL parser executes certified commands and exits cleanly
	var menuOut, menuErr bytes.Buffer
	rc := runInteractiveMenu(strings.NewReader("version --json\nexit\n"), &menuOut, &menuErr)
	if rc != 0 || !strings.Contains(menuOut.String(), `"goVersion"`) {
		t.Fatalf("interactive menu failed (rc=%d): out=%s err=%s", rc, menuOut.String(), menuErr.String())
	}
	if !strings.Contains(menuOut.String(), "oscar.sh") || !strings.Contains(menuOut.String(), "oscar.bat") {
		t.Fatalf("interactive menu banner missing host-script guidance:\n%s", menuOut.String())
	}
}

func TestCLIRefreshTLSAndHostAdminTLSRefreshWiring(t *testing.T) {
	t.Setenv("OSCAR_LIFECYCLE_ALLOW_NONROOT", "1")
	t.Setenv("OSCAR_LIFECYCLE_ALLOW_DARWIN", "1")
	dir := t.TempDir()
	_ = os.WriteFile(filepath.Join(dir, "compose.yaml"), []byte("services:\n  oscar: {}\n  gateway: {}\n"), 0o644)
	_ = os.WriteFile(filepath.Join(dir, ".env"), []byte("OSCAR_VERSION=4.5.24\nOSCAR_DEPLOYMENT_ID=11111111-2222-4333-8444-555555555555\nOSCAR_HOSTNAME=oscar-gate.local\nOSCAR_HTTPS_PORT=443\nOSCAR_BACKUP_MODE=disabled\n"), 0o600)
	_ = os.MkdirAll(filepath.Join(dir, "secrets"), 0o700)
	_ = os.WriteFile(filepath.Join(dir, "secrets", "oscar-admin-password.txt"), []byte("admin-pw\n"), 0o600)
	_ = os.WriteFile(filepath.Join(dir, "secrets", "oscar-db-password.txt"), []byte("db-pw\n"), 0o600)
	_ = os.WriteFile(filepath.Join(dir, "secrets", "postgres-bootstrap-password.txt"), []byte("pg-pw\n"), 0o600)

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

	// 3. Real hostadmin broker with DefaultExecutor executes lifecycle.Manager.RefreshTLS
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

	ctrlDir := filepath.Join(dir, "host-ipc", "host-admin-control")
	_ = os.MkdirAll(ctrlDir, 0o755)
	broker := hostadmin.NewBroker(dir, "4.5.24", mgr.Runner, mgr, nil)
	broker.ControlDir = ctrlDir
	broker.LockPath = filepath.Join(t.TempDir(), "ha.lock")

	// 3a. Valid Viewer `sanList` request preserves SPKI and adds requested SANs
	reqID1 := "aaaaaaaa-bbbb-4ccc-8ddd-111111111111"
	req1, _ := json.Marshal(map[string]any{
		"schemaVersion":  1,
		"requestId":      reqID1,
		"action":         "tls-refresh",
		"requestedBy":    "admin",
		"requestedAtUtc": "2026-12-22T10:00:00Z",
		"params":         map[string]any{"sanList": []string{"oscar-site.example.org", "192.0.2.10"}},
	})
	_ = os.WriteFile(filepath.Join(ctrlDir, "request.json"), req1, 0o644)
	if processed, err := broker.ProcessOnce(context.Background(), true); err != nil || !processed {
		t.Fatalf("ProcessOnce(1) returned processed=%v err=%v", processed, err)
	}

	rawRes1, err := os.ReadFile(filepath.Join(ctrlDir, "results", reqID1+".json"))
	if err != nil {
		t.Fatal(err)
	}
	var tr1 hostadmin.TaskResult
	if err := json.Unmarshal(rawRes1, &tr1); err != nil {
		t.Fatal(err)
	}
	if tr1.State != hostadmin.StateSucceeded || tr1.ExitCode == nil || *tr1.ExitCode != 0 {
		t.Fatalf("expected SUCCEEDED tls-refresh result, got %+v", tr1)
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

	// 3b. Invalid SAN injection request is rejected (state=FAILED, exitCode=2, data.rejected=true)
	reqID2 := "bbbbbbbb-cccc-4ddd-8eee-222222222222"
	req2, _ := json.Marshal(map[string]any{
		"schemaVersion":  1,
		"requestId":      reqID2,
		"action":         "tls-refresh",
		"requestedBy":    "admin",
		"requestedAtUtc": "2026-12-22T10:00:01Z",
		"params":         map[string]any{"sanList": []string{"ok.local", "; rm -rf /"}},
	})
	_ = os.WriteFile(filepath.Join(ctrlDir, "request.json"), req2, 0o644)
	if processed, err := broker.ProcessOnce(context.Background(), true); err != nil || !processed {
		t.Fatalf("ProcessOnce(2) returned processed=%v err=%v", processed, err)
	}
	rawRes2, err := os.ReadFile(filepath.Join(ctrlDir, "results", reqID2+".json"))
	if err != nil {
		t.Fatal(err)
	}
	var tr2 hostadmin.TaskResult
	_ = json.Unmarshal(rawRes2, &tr2)
	if tr2.State != hostadmin.StateFailed || tr2.ExitCode == nil || *tr2.ExitCode != 2 || tr2.Data["rejected"] != true {
		t.Fatalf("expected malicious sanList to be rejected (FAILED, exitCode=2), got %+v", tr2)
	}

	// 3c. Security boundary: rotateKey / extraSans are strictly REFUSED over browser bridge
	reqID3 := "cccccccc-dddd-4eee-8fff-333333333333"
	req3, _ := json.Marshal(map[string]any{
		"schemaVersion":  1,
		"requestId":      reqID3,
		"action":         "tls-refresh",
		"requestedBy":    "admin",
		"requestedAtUtc": "2026-12-22T10:00:02Z",
		"params":         map[string]any{"extraSans": []string{"rotated.local"}, "rotateKey": true},
	})
	_ = os.WriteFile(filepath.Join(ctrlDir, "request.json"), req3, 0o644)
	if processed, err := broker.ProcessOnce(context.Background(), true); err != nil || !processed {
		t.Fatalf("ProcessOnce(3) returned processed=%v err=%v", processed, err)
	}
	rawRes3, _ := os.ReadFile(filepath.Join(ctrlDir, "results", reqID3+".json"))
	var tr3 hostadmin.TaskResult
	_ = json.Unmarshal(rawRes3, &tr3)
	if tr3.State != hostadmin.StateFailed || tr3.ExitCode == nil || *tr3.ExitCode != 2 || tr3.Data["rejected"] != true {
		t.Fatalf("expected rotateKey/extraSans over browser bridge to be rejected, got %+v", tr3)
	}
	// Verify CLI `host-admin status --json` reads the published status.json cleanly
	t.Setenv("OSCAR_HOST_ADMIN_CONTROL_DIR", ctrlDir)
	out.Reset()
	errBuf.Reset()
	if code := run([]string{"host-admin", "status", "--dir", dir, "--json"}, &out, &errBuf); code != 0 {
		t.Fatalf("host-admin status --json failed (%d): %s", code, errBuf.String())
	}
	if !strings.Contains(out.String(), `"oscarVersion": "4.5.24"`) || !strings.Contains(out.String(), reqID1) {
		t.Fatalf("unexpected host-admin status --json output:\n%s", out.String())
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

func TestAllUnportedTier2CommandsFailClosed(t *testing.T) {
	cases := [][]string{
		{"init"},
		{"upgrade"},
		{"host-check"},
		{"verify"},
		{"start"},
		{"restart"},
		{"backup"},
		{"backup-verify", "20261222T000000Z"},
		{"restore"},
		{"archive", "status"},
		{"archive", "verify"},
		{"archive", "shard-legacy-buckets"},
		{"archive", "shard-legacy-buckets", "--dry-run"},
		{"usb-backup", "list-drives"},
		{"usb-backup", "status"},
		{"usb-backup", "sync"},
		{"usb-backup", "restore", "--confirm", "RESTORE"},
		{"usb-backup", "mode", "continual"},
		{"usb-backup", "verify"},
		{"continual-backup", "status"},
		{"ups", "install-agent"},
		{"ups", "remove-agent"},
		{"host-health", "install"},
		{"host-health", "uninstall"},
		{"host-admin", "install-agent"},
		{"host-admin", "uninstall-agent"},
		{"update", "enable-ui-bridge"},
		{"update", "install-agent"},
		{"update", "disable-ui-bridge"},
		{"self-update", "install-agent"},
		{"sandbox", "start"},
		{"sandbox", "stop"},
		{"training-sandbox", "status"},
		{"academy", "status"},
		{"rpm-proxy", "status"},
		{"os-patch", "status"},
		{"identify-nics"},
		{"macos", "render-lima-config"},
	}
	for _, argv := range cases {
		var out, errBuf bytes.Buffer
		code := run(argv, &out, &errBuf)
		if code == 0 {
			t.Fatalf("expected unported Tier 2 command %v to fail closed, but succeeded: %s", argv, out.String())
		}
		if !strings.Contains(errBuf.String(), "oscar.sh") || !strings.Contains(errBuf.String(), "oscar.bat") {
			t.Fatalf("expected guidance pointing to oscar.sh / oscar.bat for %v, got: %s", argv, errBuf.String())
		}
		for _, jargon := range []string{"not yet ported", "Wave 1", "stays on the native script"} {
			if strings.Contains(errBuf.String(), jargon) {
				t.Fatalf("internal developer phrasing %q leaked for %v: %s", jargon, argv, errBuf.String())
			}
		}
	}

	// Usage output must advertise ONLY certified active commands and point Tier 2 users to oscar.sh / oscar.bat
	var helpOut, helpErr bytes.Buffer
	if code := run([]string{"help"}, &helpOut, &helpErr); code != 0 {
		t.Fatalf("help failed (%d): %s", code, helpErr.String())
	}
	helpStr := helpOut.String()
	for _, forbidden := range []string{
		"oscar-ctl init",
		"oscar-ctl backup",
		"oscar-ctl archive",
		"oscar-ctl usb-backup",
		"shard-legacy-buckets",
	} {
		if strings.Contains(helpStr, forbidden) {
			t.Fatalf("printUsage still advertises fail-closed Tier 2 command %q:\n%s", forbidden, helpStr)
		}
	}
	for _, expected := range []string{
		"oscar-ctl image",
		"oscar-ctl refresh-tls",
		"oscar-ctl host-health",
		"oscar-ctl ups",
		"oscar-ctl remote-access",
		"oscar-ctl host-admin",
		"oscar-ctl update",
		"oscar-ctl tls-ensure | tls-inspect",
		"oscar-ctl verify-bundle | verify-signature",
		"oscar-ctl locales | version | help",
		"oscar.sh",
		"oscar.bat",
	} {
		if !strings.Contains(helpStr, expected) {
			t.Fatalf("printUsage missing expected certified command/guidance %q:\n%s", expected, helpStr)
		}
	}
}

func TestCLIWave1HostHealthAndUPSShadowCommands(t *testing.T) {
	dir := t.TempDir()
	cfgPath := filepath.Join(t.TempDir(), "ups.env")
	t.Setenv("OSCAR_UPS_CONFIG_FILE", cfgPath)
	t.Setenv("OSCAR_HOST_HEALTH_SKIP_SYSTEMD", "1")

	// 1. host-health status before snapshot reports available=false
	var out, errBuf bytes.Buffer
	if code := run([]string{"host-health", "status", "-Dir", dir, "-Json"}, &out, &errBuf); code != 0 {
		t.Fatalf("host-health status failed (%d): %s", code, errBuf.String())
	}
	var pre map[string]any
	if err := json.Unmarshal(out.Bytes(), &pre); err != nil || pre["available"] != false {
		t.Fatalf("expected available=false before snapshot, got %s", out.String())
	}

	// 2. host-health snapshot --json publishes status.json
	out.Reset()
	errBuf.Reset()
	if code := run([]string{"host-health", "snapshot", "--dir", dir, "--json"}, &out, &errBuf); code != 0 {
		t.Fatalf("host-health snapshot failed (%d): %s", code, errBuf.String())
	}
	var hhSnap map[string]any
	if err := json.Unmarshal(out.Bytes(), &hhSnap); err != nil || hhSnap["schemaVersion"] != float64(1) {
		t.Fatalf("invalid host-health snapshot JSON: %s", out.String())
	}

	// 3. ups simulate with PowerShell -PascalCase flags + ups status --json + ups shutdown -DryRun -NoHostPowerOff
	out.Reset()
	errBuf.Reset()
	if code := run([]string{"ups", "simulate", "-Dir", dir, "-State", "ON_BATTERY", "-BatteryPct", "55", "-RuntimeSeconds", "600", "-Json"}, &out, &errBuf); code != 0 {
		t.Fatalf("ups simulate failed (%d): %s", code, errBuf.String())
	}
	var simSnap map[string]any
	if err := json.Unmarshal(out.Bytes(), &simSnap); err != nil || simSnap["status"] != "ON_BATTERY" || simSnap["batteryChargePct"] != float64(55) {
		t.Fatalf("unexpected ups simulate output: %s", out.String())
	}

	out.Reset()
	errBuf.Reset()
	if code := run([]string{"ups", "shutdown", "-Dir", dir, "-DryRun", "-NoHostPowerOff", "-Reason", "cli-test"}, &out, &errBuf); code != 0 {
		t.Fatalf("ups shutdown -DryRun failed (%d): %s", code, errBuf.String())
	}
	if !strings.Contains(out.String(), "CHECKPOINT;") || !strings.Contains(out.String(), "power-off skipped") {
		t.Fatalf("unexpected ups shutdown dry-run output:\n%s", out.String())
	}

	// 4. --help exits 0 with usage on Wave 1 subcommands and verify-bundle
	for _, helpArgs := range [][]string{
		{"host-health", "snapshot", "--help"},
		{"host-health", "status", "--help"},
		{"ups", "status", "--help"},
		{"ups", "poll", "--help"},
		{"ups", "simulate", "--help"},
		{"ups", "shutdown", "--help"},
		{"verify-bundle", "--help"},
	} {
		out.Reset()
		errBuf.Reset()
		if code := run(helpArgs, &out, &errBuf); code != 0 || !strings.Contains(out.String(), "Usage:") {
			t.Fatalf("expected exit 0 + Usage for %v, got code=%d out=%q err=%q", helpArgs, code, out.String(), errBuf.String())
		}
	}

	// 5. verify-bundle honors OSCAR_RELEASE_DIR when --dir is omitted
	bundleDir := t.TempDir()
	payload := []byte("hello-oscar\n")
	sum := sha256.Sum256(payload)
	_ = os.WriteFile(filepath.Join(bundleDir, "sample.txt"), payload, 0o644)
	_ = os.WriteFile(filepath.Join(bundleDir, "SHA256SUMS"), []byte(hex.EncodeToString(sum[:])+" *sample.txt\n"), 0o644)
	t.Setenv("OSCAR_RELEASE_DIR", bundleDir)
	out.Reset()
	errBuf.Reset()
	if code := run([]string{"verify-bundle", "--no-receipt", "--json"}, &out, &errBuf); code != 0 {
		t.Fatalf("verify-bundle via OSCAR_RELEASE_DIR failed (%d): out=%q err=%q", code, out.String(), errBuf.String())
	}
	if !strings.Contains(out.String(), `"verifiedFiles": 1`) {
		t.Fatalf("unexpected verify-bundle JSON output: %s", out.String())
	}

	// 6. ups agent-watch (disabled -> clean exit 0), ups configure explicit out-of-range rejection,
	//    and update prune-after-upgrade + write-idle-status CLI commands.
	t.Setenv("OSCAR_UPS_ALLOW_NONROOT", "1")
	t.Setenv("OSCAR_UPDATE_ALLOW_NONROOT", "1")
	t.Setenv("OSCAR_UPDATE_SKIP_SYSTEMD", "1")
	t.Setenv("OSCAR_UPDATE_SKIP_PRUNE", "1")

	out.Reset()
	errBuf.Reset()
	if code := run([]string{"ups", "agent-watch", "--dir", dir, "--interval", "1"}, &out, &errBuf); code != 0 {
		t.Fatalf("ups agent-watch (disabled config) should exit 0, got %d: %s", code, errBuf.String())
	}

	out.Reset()
	errBuf.Reset()
	if code := run([]string{"ups", "configure", "--dir", dir, "--min-battery-pct", "0"}, &out, &errBuf); code == 0 {
		t.Fatalf("expected ups configure --min-battery-pct 0 to fail closed")
	}

	updDir := t.TempDir()
	_ = os.MkdirAll(filepath.Join(updDir, "host-ipc", "update-control"), 0o755)
	_ = os.WriteFile(filepath.Join(updDir, ".env"), []byte("OSCAR_VERSION=4.6.0\n"), 0o600)
	out.Reset()
	errBuf.Reset()
	if code := run([]string{"update", "prune-after-upgrade", "--dir", updDir}, &out, &errBuf); code != 0 {
		t.Fatalf("update prune-after-upgrade failed (%d): out=%q err=%q", code, out.String(), errBuf.String())
	}
	if !strings.Contains(out.String(), "Skipping post-upgrade cleanup") {
		t.Fatalf("unexpected update prune-after-upgrade output: %q", out.String())
	}

	out.Reset()
	errBuf.Reset()
	if code := run([]string{"update", "write-idle-status", "--dir", updDir, "--action", "enable-ui-bridge", "--message", "Ready."}, &out, &errBuf); code != 0 {
		t.Fatalf("update write-idle-status failed (%d): %s", code, errBuf.String())
	}
	stBytes, err := os.ReadFile(filepath.Join(updDir, "host-ipc", "update-control", "status.json"))
	if err != nil || !strings.Contains(string(stBytes), `"state": "IDLE"`) {
		t.Fatalf("expected IDLE status.json written by write-idle-status, err=%v raw=%q", err, string(stBytes))
	}

	// Verify cleaned runner.ReleaseDir is passed to update.NewManager even when --dir has a trailing path separator
	out.Reset()
	errBuf.Reset()
	dirWithSlash := updDir + string(os.PathSeparator)
	if code := run([]string{"update", "status", "--dir", dirWithSlash, "--json"}, &out, &errBuf); code != 0 {
		t.Fatalf("update status --dir with trailing slash failed (%d): %s", code, errBuf.String())
	}
	var stDoc map[string]any
	if jerr := json.Unmarshal([]byte(out.String()), &stDoc); jerr != nil {
		t.Fatalf("invalid update status JSON: %v (%q)", jerr, out.String())
	}
	gotRelDir, _ := stDoc["releaseDir"].(string)
	wantRelDir, _ := filepath.EvalSymlinks(updDir)
	if gotRelDir != wantRelDir {
		t.Fatalf("expected cleaned releaseDir %q (no trailing slash), got %q", wantRelDir, gotRelDir)
	}
}

func TestCLIHelpFlagsUnknownFlagsAndMissingSnapshotHint(t *testing.T) {
	// 1. Every subcommand --help / -h exits 0 with clean usage and empty stderr
	helpCases := []struct {
		argv []string
		want []string
	}{
		{[]string{"version", "--help"}, []string{"Usage: oscar-ctl version"}},
		{[]string{"version", "-h"}, []string{"Usage: oscar-ctl version"}},
		{[]string{"verify-signature", "--help"}, []string{"Usage: oscar-ctl verify-signature", "--file", "--sig", "--pubkey"}},
		{[]string{"tls-ensure", "--help"}, []string{"Usage: oscar-ctl tls-ensure", "--dir"}},
		{[]string{"tls-inspect", "--help"}, []string{"Usage: oscar-ctl tls-inspect", "--dir"}},
		{[]string{"locales", "--help"}, []string{"Usage: oscar-ctl locales"}},
		{[]string{"image", "--help"}, []string{"OSCAR Bare-Metal", "--list-drives"}},
		{[]string{"image", "--hostname", "portal-01", "--help"}, []string{"OSCAR Bare-Metal", "--list-drives"}},
		{[]string{"internal-exec", "--help"}, []string{"Usage: oscar-ctl internal-exec"}},
		{[]string{"host-health", "--help"}, []string{"Usage: oscar-ctl host-health", "status", "snapshot", "--quiet"}},
		{[]string{"host-health", "-h"}, []string{"Usage: oscar-ctl host-health", "status", "snapshot", "--quiet"}},
		{[]string{"ups", "--help"}, []string{"Usage: oscar-ctl ups", "status", "simulate", "poll", "configure", "shutdown", "agent-watch"}},
		{[]string{"ups", "-h"}, []string{"Usage: oscar-ctl ups", "status", "simulate", "poll", "configure", "shutdown", "agent-watch"}},
		{[]string{"update", "poll-bridge", "--help"}, []string{"Usage: oscar-ctl update poll-bridge"}},
		{[]string{"update", "run-once", "--help"}, []string{"Usage: oscar-ctl update poll-bridge"}},
		{[]string{"update", "write-idle-status", "--help"}, []string{"Usage: oscar-ctl update write-idle-status"}},
		{[]string{"update", "write-completed-status", "--help"}, []string{"Usage: oscar-ctl update write-completed-status"}},
		{[]string{"update", "prune-after-upgrade", "--help"}, []string{"Usage: oscar-ctl update prune-after-upgrade"}},
	}
	for _, tc := range helpCases {
		var out, errBuf bytes.Buffer
		code := run(tc.argv, &out, &errBuf)
		if code != 0 || errBuf.Len() != 0 {
			t.Fatalf("%v: expected exit 0 and empty stderr, got code=%d out=%q err=%q", tc.argv, code, out.String(), errBuf.String())
		}
		for _, want := range tc.want {
			if !strings.Contains(out.String(), want) {
				t.Fatalf("%v: stdout missing %q:\n%s", tc.argv, want, out.String())
			}
		}
	}

	// 2. Unknown top-level flag reports "unknown flag" cleanly (exit 2)
	for _, flagArg := range []string{"--bogus", "-z"} {
		var out, errBuf bytes.Buffer
		code := run([]string{flagArg}, &out, &errBuf)
		if code != 2 {
			t.Fatalf("%s: expected exit 2, got %d", flagArg, code)
		}
		if !strings.Contains(errBuf.String(), "unknown flag") || strings.Contains(errBuf.String(), "unknown command") || !strings.Contains(errBuf.String(), "Run 'oscar-ctl --help' for usage.") {
			t.Fatalf("%s: unexpected stderr: %q", flagArg, errBuf.String())
		}
	}

	// 3. Unknown top-level command reports "unknown command" cleanly (exit 2)
	{
		var out, errBuf bytes.Buffer
		code := run([]string{"not-a-command"}, &out, &errBuf)
		if code != 2 || !strings.Contains(errBuf.String(), "unknown command") || !strings.Contains(errBuf.String(), "Run 'oscar-ctl --help' for usage.") {
			t.Fatalf("unknown command: code=%d err=%q", code, errBuf.String())
		}
	}

	// 4. host-health status missing-snapshot hint points to oscar.sh / oscar.bat
	{
		var out, errBuf bytes.Buffer
		code := run([]string{"host-health", "status", "--dir", t.TempDir()}, &out, &errBuf)
		if code != 0 {
			t.Fatalf("host-health status failed (%d): %s", code, errBuf.String())
		}
		for _, want := range []string{"sudo bash ./oscar.sh host-health snapshot", `.\oscar.bat host-health snapshot`} {
			if !strings.Contains(out.String(), want) {
				t.Fatalf("host-health missing-snapshot output missing %q:\n%s", want, out.String())
			}
		}
		if strings.Contains(out.String(), "oscar-ctl host-health snapshot") {
			t.Fatalf("host-health missing-snapshot output still recommends bare oscar-ctl:\n%s", out.String())
		}
	}

	// 5. Uninitialized `oscar-ctl status` exits non-zero with clear init guidance
	{
		uninitDir := t.TempDir()
		_ = os.WriteFile(filepath.Join(uninitDir, "compose.yaml"), []byte("services:\n  oscar: {}\n"), 0o644)
		t.Setenv("OSCAR_LIFECYCLE_ALLOW_DARWIN", "1")
		var out, errBuf bytes.Buffer
		code := run([]string{"status", "--dir", uninitDir}, &out, &errBuf)
		if code == 0 {
			t.Fatalf("expected uninitialized status to return non-zero exit code, got 0 (out=%q)", out.String())
		}
		for _, want := range []string{"not initialized", "oscar.sh init", "oscar.bat init"} {
			if !strings.Contains(errBuf.String(), want) {
				t.Fatalf("uninitialized status stderr missing %q: %q", want, errBuf.String())
			}
		}
	}
}
