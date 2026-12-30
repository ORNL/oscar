package lifecycle

import (
	"archive/zip"
	"context"
	"encoding/base64"
	"encoding/json"
	"errors"
	"io"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func TestWave2DGuardsHardening(t *testing.T) {
	mgr, dir := seedConfiguredRelease(t)

	// 1. IsBaseConfigured requires non-empty oscar-admin-password.txt
	if !mgr.IsConfigured() {
		t.Fatal("expected seeded release to be configured")
	}
	adminPwPath := filepath.Join(dir, "secrets", "oscar-admin-password.txt")
	_ = os.WriteFile(adminPwPath, nil, 0o600)
	if mgr.IsConfigured() {
		t.Fatal("expected empty oscar-admin-password.txt to report configured=false")
	}
	_ = os.WriteFile(adminPwPath, []byte("admin-pw\n"), 0o600)

	// 2. AssertManagedEnvironmentBindings rejects Compose-interpreted chars & relative archive path
	origEnv, _ := os.ReadFile(filepath.Join(dir, ".env"))
	_ = os.WriteFile(filepath.Join(dir, ".env"), append(origEnv, []byte("OSCAR_ARCHIVE_DIR=./relative/archive\n")...), 0o600)
	if err := mgr.AssertManagedEnvironmentBindings(); err == nil {
		t.Fatal("expected relative OSCAR_ARCHIVE_DIR to be rejected")
	}
	_ = os.WriteFile(filepath.Join(dir, ".env"), append(origEnv, []byte("OSCAR_ARCHIVE_DIR=/srv/oscar/$EVIL\n")...), 0o600)
	if err := mgr.AssertManagedEnvironmentBindings(); err == nil {
		t.Fatal("expected $-containing OSCAR_ARCHIVE_DIR to be rejected")
	}
	_ = os.WriteFile(filepath.Join(dir, ".env"), origEnv, 0o600)

	// 3. AssertDeploymentVolumeOwnership inspects BOTH oscar_oscar_state & oscar_postgres_data with com.botts.oscar.deployment-id
	var inspectedVols []string
	mgr.Runner.ExecOverride = func(_ context.Context, _ string, args []string, _ io.Reader) (string, string, int, error) {
		joined := strings.Join(args, " ")
		if strings.Contains(joined, "volume inspect") {
			if !strings.Contains(joined, "com.botts.oscar.deployment-id") {
				return "", "wrong label", 1, errors.New("wrong label")
			}
			vol := args[len(args)-1]
			inspectedVols = append(inspectedVols, vol)
			if vol == "oscar_postgres_data" {
				return "oscar|<no value>\n", "", 0, nil
			}
			return "oscar|11111111-2222-4333-8444-555555555555\n", "", 0, nil
		}
		return "", "", 0, nil
	}
	if err := mgr.AssertDeploymentVolumeOwnership(context.Background()); err == nil || !strings.Contains(err.Error(), "oscar_postgres_data") {
		t.Fatalf("expected unlabeled oscar_postgres_data to fail closed, got: %v", err)
	}
	if len(inspectedVols) != 2 {
		t.Fatalf("expected both volumes inspected, got %v", inspectedVols)
	}
}

func TestWave2DCheckVersionedReleaseStorageGuardrail(t *testing.T) {
	// 1. Healthy sibling layout: zero warnings, CheckReport.OK stays true
	root := t.TempDir()
	relDir := filepath.Join(root, "oscar-4.6.0")
	_ = os.MkdirAll(relDir, 0o755)
	_ = os.WriteFile(filepath.Join(relDir, ".env"), []byte(
		"OSCAR_ARCHIVE_DIR="+filepath.Join(root, "oscar-storage", "archive")+"\n"+
			"OSCAR_BACKUP_MODE=single\n"+
			"OSCAR_BACKUP_DIR="+filepath.Join(root, "oscar-storage", "backups")+"\n",
	), 0o600)
	if w := CheckStoragePathsInVersionedRelease(relDir); len(w) != 0 {
		t.Fatalf("healthy sibling layout triggered false-positive warning: %v", w)
	}

	// 2. Nested .../releases/4.5.24/oscar-storage/archive triggers clear warning
	nested := filepath.Join(root, "releases", "4.5.24", "oscar-4.5.24")
	_ = os.MkdirAll(nested, 0o755)
	_ = os.WriteFile(filepath.Join(nested, ".env"), []byte(
		"OSCAR_ARCHIVE_DIR="+filepath.Join(root, "releases", "4.5.24", "oscar-storage", "archive")+"\n"+
			"OSCAR_BACKUP_MODE=disabled\n",
	), 0o600)
	w := CheckStoragePathsInVersionedRelease(nested)
	if len(w) != 1 || !strings.Contains(w[0], "OSCAR_ARCHIVE_DIR") || !strings.Contains(w[0], "releases/4.5.24") {
		t.Fatalf("expected releases/4.5.24 warning, got: %v", w)
	}

	// 3. Windows nested C:\oscar\releases\4.5.24\oscar-storage\backups & direct release-dir containment
	winRel := filepath.Join(root, "win-rel")
	_ = os.MkdirAll(winRel, 0o755)
	_ = os.WriteFile(filepath.Join(winRel, ".env"), []byte(
		`OSCAR_ARCHIVE_DIR=C:\oscar\releases\4.5.24\oscar-storage\archive`+"\n"+
			"OSCAR_BACKUP_MODE=single\n"+
			`OSCAR_BACKUP_DIR=C:\oscar\oscar-4.5.24\backups`+"\n",
	), 0o600)
	wWin := CheckStoragePathsInVersionedRelease(winRel)
	if len(wWin) != 2 {
		t.Fatalf("expected 2 Windows versioned-release warnings, got %d: %v", len(wWin), wWin)
	}

	// 4. Non-release sibling name oscar-4.6.0-storage MUST NOT false-positive (both POSIX & native layouts)
	_ = os.WriteFile(filepath.Join(relDir, ".env"), []byte(
		"OSCAR_ARCHIVE_DIR=/srv/oscar/oscar-4.6.0-storage/archive\n"+
			"OSCAR_BACKUP_MODE=disabled\n",
	), 0o600)
	if wNon := CheckStoragePathsInVersionedRelease(relDir); len(wNon) != 0 {
		t.Fatalf("non-release sibling oscar-4.6.0-storage triggered false positive: %v", wNon)
	}
	// 5. Windows drive normalization must collapse slashes to single-slash C:/... (never C://...)
	if got := normalizeStorageProbePath(`c:\oscar-probe-nonexistent\releases\4.5.24\..\oscar-storage\archive`, relDir); got != "C:/oscar-probe-nonexistent/releases/oscar-storage/archive" {
		t.Fatalf("unexpected Windows path normalization: %q", got)
	}
}

func TestWave2DStopOrderedShutdownAndStatus(t *testing.T) {
	mgr, _ := seedConfiguredRelease(t)

	var calls []string
	mgr.Runner.ExecOverride = func(_ context.Context, name string, args []string, _ io.Reader) (string, string, int, error) {
		joined := name + " " + strings.Join(args, " ")
		calls = append(calls, joined)
		switch {
		case strings.Contains(joined, "info --format"):
			return "27.5.1\n", "", 0, nil
		case strings.Contains(joined, "label=com.docker.compose.service=tunnel"):
			return "tun-cid\n", "", 0, nil
		case strings.Contains(joined, "label=com.docker.compose.project=oscar") && strings.Contains(joined, "ps -q"):
			return "stray-cid\n", "", 0, nil
		case strings.Contains(joined, " compose ") && strings.HasSuffix(joined, " ps"):
			return "NAME   STATUS\noscar-1 Up 1h\n", "", 0, nil
		default:
			return "", "", 0, nil
		}
	}

	// 1. Ordered Stop: tunnel -> gateway -> oscar -> postgres -> project sweep
	if err := mgr.Stop(context.Background()); err != nil {
		t.Fatalf("Stop failed: %v", err)
	}
	var stopOrder []string
	for _, c := range calls {
		switch {
		case strings.Contains(c, "stop tun-cid"):
			stopOrder = append(stopOrder, "tunnel")
		case strings.HasSuffix(c, " stop gateway"):
			stopOrder = append(stopOrder, "gateway")
		case strings.HasSuffix(c, " stop oscar"):
			stopOrder = append(stopOrder, "oscar")
		case strings.HasSuffix(c, " stop postgres"):
			stopOrder = append(stopOrder, "postgres")
		case strings.Contains(c, "stop stray-cid"):
			stopOrder = append(stopOrder, "sweep")
		}
		if strings.Contains(c, " down") || strings.Contains(c, "gateway oscar") {
			t.Fatalf("forbidden compose down or multi-service stop invoked: %s", c)
		}
	}
	wantOrder := "tunnel,gateway,oscar,postgres,sweep"
	if strings.Join(stopOrder, ",") != wantOrder {
		t.Fatalf("wrong stop order: got %v want %s (all calls=%v)", stopOrder, wantOrder, calls)
	}

	// 2. Non-root Status prints /admin/ URL and companion statuses and exits cleanly when stopped
	mgr.IsAdminFunc = func() bool { return false }
	rep, err := mgr.Status(context.Background())
	if err != nil {
		t.Fatalf("non-root Status failed: %v", err)
	}
	if rep.OscarURL != "https://gate-alpha.local:8443/admin/" {
		t.Fatalf("unexpected OSCAR URL: %q", rep.OscarURL)
	}
	out := FormatStatusReport(rep)
	for _, want := range []string{"OSCAR URL: https://gate-alpha.local:8443/admin/", "Remote Access (Headscale/WireGuard): disabled", "RPM Edge Proxy: disabled", "UPS monitoring:"} {
		if !strings.Contains(out, want) {
			t.Fatalf("FormatStatusReport missing %q:\n%s", want, out)
		}
	}
}

func TestWave2DStatusUninitializedReturnsActionableError(t *testing.T) {
	dir := t.TempDir()
	_ = os.WriteFile(filepath.Join(dir, "compose.yaml"), []byte("services:\n  oscar: {}\n"), 0o644)

	mgr, err := NewManager(dir, "docker")
	if err != nil {
		t.Fatal(err)
	}
	mgr.AllowDarwinTest = true
	dockerCalled := false
	mgr.Runner.ExecOverride = func(_ context.Context, _ string, _ []string, _ io.Reader) (string, string, int, error) {
		dockerCalled = true
		return "", "", 0, nil
	}

	_, err = mgr.Status(context.Background())
	if err == nil {
		t.Fatal("expected uninitialized Status to fail closed with an actionable error")
	}
	if dockerCalled {
		t.Fatal("uninitialized Status should fail before invoking Docker")
	}
	for _, want := range []string{"not initialized", "oscar.sh init", "oscar.bat init"} {
		if !strings.Contains(err.Error(), want) {
			t.Fatalf("uninitialized Status error missing %q: %v", want, err)
		}
	}
}

func TestWave2DSupportBundleRedactionAndZipContract(t *testing.T) {
	mgr, dir := seedConfiguredRelease(t)

	// Seed sensitive values in .env, ups/status.json, and mocked docker inspect/logs/volume config.json
	_ = os.WriteFile(filepath.Join(dir, ".env"), []byte(
		"OSCAR_VERSION=4.6.0\n"+
			"OSCAR_DEPLOYMENT_ID=11111111-2222-4333-8444-555555555555\n"+
			"OSCAR_HOSTNAME=gate-alpha.local\n"+
			"OSCAR_HTTPS_PORT=8443\n"+
			"OSCAR_BACKUP_MODE=disabled\n"+
			"OSCAR_OIDC_CLIENT_SECRET=TopSecretOidcValue99\n"+
			"OSCAR_EMPTY_VAR=\n",
	), 0o600)
	_ = os.MkdirAll(filepath.Join(dir, "ups"), 0o755)
	_ = os.WriteFile(filepath.Join(dir, "ups", "status.json"), []byte(`{"status":"ONLINE","operatorEmail":"alice@example.org"}`), 0o644)

	rawConfig := `{"cookieName":"OSCAR_SESSION","password":"ConfigPassword99","passwordFile":"/run/secrets/db","bigId":9007199254740993,"rtspUrl":"rtsp://admin:CamPass77@192.0.2.50:554/stream"}`
	rawOscLog := "2026-12-22T12:00:00Z ERROR Authorization: Bearer SuperSecretJwtToken123456\n" +
		"2026-12-22T12:00:01Z WARN Cookie: OSCAR_SESSION=sess_abc123; theme=dark\n" +
		"-----BEGIN RSA PRIVATE KEY-----\nMIIEowIBAAKCAQEAshouldNeverAppear\n-----END RSA PRIVATE KEY-----\n" +
		"2026-12-22T12:00:02Z INFO contact bob.smith@ornl.gov token=live_tok_987654\n"

	mgr.Runner.ExecOverride = func(_ context.Context, name string, args []string, stdin io.Reader) (string, string, int, error) {
		joined := name + " " + strings.Join(args, " ")
		switch {
		case strings.Contains(joined, "info --format"):
			return "27.5.1\n", "", 0, nil
		case strings.Contains(joined, "ps -a -q"):
			return "cid-oscar\n", "", 0, nil
		case strings.Contains(joined, "inspect --format {{.Name}}"):
			return "/oscar-oscar-1\n", "", 0, nil
		case strings.Contains(joined, "inspect cid-oscar"):
			return `[{"Name":"/oscar-oscar-1","Config":{"Image":"oscar:4.6.0","Env":["SECRET_ENV=ShouldBeStripped123"]},"Mounts":[{"Destination":"/run/secrets/db","Source":"/host/sec"},{"Destination":"/var/lib/oscar","Source":"/vol"}],"State":{"Status":"running","Health":{"Status":"healthy"}}}]`, "", 0, nil
		case strings.Contains(joined, "logs --timestamps"):
			return rawOscLog, "", 0, nil
		case strings.Contains(joined, "volume inspect oscar_oscar_state"):
			return "[]\n", "", 0, nil
		case strings.Contains(joined, "--entrypoint sh"):
			if stdin == nil {
				return "", "expected stdin script", 1, errors.New("missing stdin")
			}
			out := "FILE:config.json:" + base64.StdEncoding.EncodeToString([]byte(rawConfig)) + "\n" +
				"FILE:oscar.log:" + base64.StdEncoding.EncodeToString([]byte(rawOscLog)) + "\n" +
				"FILE:../evil.txt:" + base64.StdEncoding.EncodeToString([]byte("traversal")) + "\n"
			return out, "", 0, nil
		default:
			return "", "", 0, nil
		}
	}

	// 1. Refuse writing inside offline bundle ReleaseDir when SHA256SUMS exists
	_ = os.WriteFile(filepath.Join(dir, "SHA256SUMS"), []byte("abc  oscar.sh\n"), 0o644)
	if _, err := mgr.ExportSupportBundle(context.Background(), SupportBundleOptions{
		OutputPath: filepath.Join(dir, "inside.zip"),
		TailLines:  50,
	}); err == nil {
		t.Fatal("expected SHA256SUMS offline-bundle output-path refusal")
	}

	// 2. Export outside ReleaseDir and inspect every ZIP invariant
	outZip := filepath.Join(t.TempDir(), "support-test.zip")
	res, err := mgr.ExportSupportBundle(context.Background(), SupportBundleOptions{
		OutputPath: outZip,
		TailLines:  50,
	})
	if err != nil {
		t.Fatalf("ExportSupportBundle failed: %v", err)
	}
	if res.TotalRedactions < 8 || res.ErrorLineCount < 1 || res.WarnLineCount < 1 {
		t.Fatalf("unexpected support bundle metrics: %+v", res)
	}

	zr, err := zip.OpenReader(res.OutputPath)
	if err != nil {
		t.Fatal(err)
	}
	defer zr.Close()

	if len(zr.File) < 5 || zr.File[0].Name != "summary.json" || zr.File[1].Name != "redaction-report.json" {
		t.Fatalf("summary.json and redaction-report.json must be first two ZIP entries, got: %v", zr.File[0].Name)
	}

	contents := map[string]string{}
	for _, zf := range zr.File {
		rc, err := zf.Open()
		if err != nil {
			t.Fatal(err)
		}
		b, _ := io.ReadAll(rc)
		_ = rc.Close()
		contents[zf.Name] = string(b)
		if strings.Contains(zf.Name, "..") || strings.Contains(zf.Name, "evil.txt") {
			t.Fatalf("path traversal entry leaked into ZIP: %s", zf.Name)
		}
		for _, secret := range []string{
			"TopSecretOidcValue99",
			"ConfigPassword99",
			"CamPass77",
			"SuperSecretJwtToken123456",
			"sess_abc123",
			"MIIEowIBAAKCAQEAshouldNeverAppear",
			"ShouldBeStripped123",
			"/run/secrets/db",
			"alice@example.org",
			"bob.smith@ornl.gov",
			"live_tok_987654",
		} {
			if strings.Contains(string(b), secret) {
				t.Fatalf("SECRET LEAKED in ZIP entry %s: %q\n%s", zf.Name, secret, string(b))
			}
		}
	}

	// Verify SAFE_KEY cookieName, bigId integer precision (UseNumber), and empty .env var preserved
	cfgText := contents["volume/config.redacted.json"]
	for _, must := range []string{`"cookieName": "OSCAR_SESSION"`, `"bigId": 9007199254740993`, `"[REDACTED_SECRET_FILE]"`} {
		if !strings.Contains(cfgText, must) {
			t.Fatalf("volume/config.redacted.json missing %q:\n%s", must, cfgText)
		}
	}
	if !strings.Contains(contents["host/env.redacted.txt"], "OSCAR_EMPTY_VAR=") {
		t.Fatalf("expected empty .env key preserved:\n%s", contents["host/env.redacted.txt"])
	}
	var report map[string]any
	if err := json.Unmarshal([]byte(contents["redaction-report.json"]), &report); err != nil {
		t.Fatalf("invalid redaction-report.json: %v", err)
	}
	if report["policy"] != "automatic-edge-redaction" {
		t.Fatalf("unexpected redaction-report.json: %+v", report)
	}
}
