package backend

import (
	"os"
	"reflect"
	"regexp"
	"strings"
	"testing"

	"github.com/ORNL/oscar/oscar-ctl/pkg/i18n"
)

func TestImagerServiceBindingFQN(t *testing.T) {
	// Because ImagerService lives in non-main package "backend", its Go PkgPath is
	// identical across both `go test` and `go build` binaries!
	typ := reflect.TypeOf(ImagerService{})
	want := "github.com/ORNL/oscar/oscar-imager/backend.ImagerService."
	if got := typ.PkgPath() + "." + typ.Name() + "."; got != want {
		t.Fatalf("unexpected Wails v3 service prefix: got %q, want %q", got, want)
	}
	js, err := os.ReadFile("../frontend/app.js")
	if err != nil {
		t.Fatalf("read ../frontend/app.js: %v", err)
	}
	if !strings.Contains(string(js), `const SERVICE_PREFIX = "`+want+`";`) {
		t.Fatalf("frontend/app.js SERVICE_PREFIX does not match Go FQN %q", want)
	}
}

func TestImagerServiceBootstrapAndArtifactAllowlist(t *testing.T) {
	svc := NewImagerService()
	info, err := svc.Bootstrap()
	if err != nil {
		t.Fatalf("Bootstrap failed: %v", err)
	}
	if len(info.Locales.Index.Languages) != 11 {
		t.Fatalf("expected 11 locales in Bootstrap, got %d", len(info.Locales.Index.Languages))
	}
	if info.DefaultInstallDir == "" {
		t.Fatal("expected non-empty DefaultInstallDir")
	}
	pw, err := svc.GeneratePassword(4, 4)
	if err != nil || len(pw) != 19 {
		t.Fatalf("unexpected generated password %q (err=%v)", pw, err)
	}
	// Arbitrary unallowlisted artifact kind must be rejected
	if err := svc.OpenArtifact("arbitrary-evil-path"); err == nil {
		t.Fatal("expected unallowlisted artifact kind to be rejected")
	}
}

func TestInspectCacheDetectsStaleVersionVsLatest(t *testing.T) {
	cdir := t.TempDir()
	t.Setenv("OSCAR_INSTALLER_CACHE_DIR", cdir)

	iso := cdir + "/ubuntu-26.04.1-live-server-amd64.iso"
	bundle := cdir + "/oscar-4.5.17-ubuntu-x86_64-offline-full.zip"
	for _, f := range []string{iso, iso + ".verified.sha256", bundle, bundle + ".verified.sha256"} {
		if err := os.WriteFile(f, []byte("ok"), 0o644); err != nil {
			t.Fatal(err)
		}
	}

	svc := NewImagerService()
	stale := svc.InspectCache("server", "26.04", "4.5.24")
	if stale.MatchesLatestUSB || stale.ReadyForUSB {
		t.Fatalf("expected cached 4.5.17 NOT to match latest 4.5.24: %+v", stale)
	}
	if stale.BundleCachedVersion != "4.5.17" {
		t.Fatalf("expected BundleCachedVersion=4.5.17, got %q", stale.BundleCachedVersion)
	}

	fresh := svc.InspectCache("server", "26.04", "4.5.17")
	if !fresh.MatchesLatestUSB || !fresh.ReadyForUSB {
		t.Fatalf("expected cached 4.5.17 to match latest 4.5.17: %+v", fresh)
	}
}

func TestFrontendContractHiddenAndJSONFields(t *testing.T) {
	css, err := os.ReadFile("../frontend/styles.css")
	if err != nil {
		t.Fatalf("read ../frontend/styles.css: %v", err)
	}
	if !strings.Contains(string(css), "[hidden]") || !strings.Contains(string(css), "display: none !important") {
		t.Fatal("frontend/styles.css must enforce [hidden] { display: none !important; } so author display rules cannot reveal hidden panels")
	}

	js, err := os.ReadFile("../frontend/app.js")
	if err != nil {
		t.Fatalf("read ../frontend/app.js: %v", err)
	}
	jsStr := string(js)
	for _, needle := range []string{"d.id", "d.label", "d.bus", "found.defaultKeyboard", "installedVersion", "st.message", "existing.message"} {
		if !strings.Contains(jsStr, needle) {
			t.Fatalf("frontend/app.js missing canonical backend JSON field %q", needle)
		}
	}
	if strings.Contains(jsStr, "currentVersion") {
		t.Fatal("frontend/app.js must read installedVersion (matching imager.LocalInstallStatus JSON), not stale currentVersion")
	}
}

func TestResolveUSBWebAdminPasswordAutoInitDefault(t *testing.T) {
	// 1. Auto-init enabled with blank password (the default GUI setting!) must auto-generate a strong password + PBKDF2 hash
	plain, hash, err := resolveUSBWebAdminPassword(true, "")
	if err != nil {
		t.Fatalf("resolveUSBWebAdminPassword(true, empty) failed: %v", err)
	}
	if len(plain) < 14 {
		t.Fatalf("expected auto-generated OSCAR web password >= 14 chars, got %q", plain)
	}
	if !strings.HasPrefix(hash, "# PBKDF2_PREENCODED:PBKDF2WithHmacSHA256:") {
		t.Fatalf("expected PBKDF2_PREENCODED hash, got %q", hash)
	}
	if strings.Contains(hash, plain) {
		t.Fatal("hash must never contain plaintext password")
	}

	// 2. Auto-init disabled with blank password returns empty without error
	plain2, hash2, err := resolveUSBWebAdminPassword(false, "")
	if err != nil || plain2 != "" || hash2 != "" {
		t.Fatalf("expected empty result when autoInit=false & blank, got plain=%q hash=%q err=%v", plain2, hash2, err)
	}

	// 3. Explicit weak password (< 14 chars) is still rejected
	if _, _, err := resolveUSBWebAdminPassword(true, "too-short"); err == nil {
		t.Fatal("expected weak OSCAR web password to be rejected")
	}
}

func TestFrontendI18nDialogAndWindowContracts(t *testing.T) {
	htmlBytes, err := os.ReadFile("../frontend/index.html")
	if err != nil {
		t.Fatalf("read ../frontend/index.html: %v", err)
	}
	html := string(htmlBytes)

	// 1. Narrow dialogs must apply .dialog-narrow to <dialog> (not shrink only child <form>)
	for _, needle := range []string{
		`<dialog id="confirm-usb-dialog" class="dialog-narrow"`,
		`<dialog id="bios-dialog" class="dialog-narrow"`,
	} {
		if !strings.Contains(html, needle) {
			t.Fatalf("frontend/index.html missing narrow dialog class on <dialog>: %s", needle)
		}
	}

	cssBytes, err := os.ReadFile("../frontend/styles.css")
	if err != nil {
		t.Fatalf("read ../frontend/styles.css: %v", err)
	}
	if !strings.Contains(string(cssBytes), "dialog.dialog-narrow") {
		t.Fatal("frontend/styles.css must style dialog.dialog-narrow directly on <dialog>")
	}

	// 2. Every data-i18n* attribute in index.html must resolve in all 11 embedded locale packs
	cat, err := i18n.LoadEmbedded()
	if err != nil {
		t.Fatalf("i18n.LoadEmbedded failed: %v", err)
	}
	keyRe := regexp.MustCompile(`data-i18n(?:-[a-z-]+)?="([^"]+)"`)
	matches := keyRe.FindAllStringSubmatch(html, -1)
	if len(matches) < 50 {
		t.Fatalf("expected >= 50 data-i18n attributes in index.html, got %d", len(matches))
	}
	for _, m := range matches {
		key := m[1]
		if got := cat.T("en", key); got == "" || got == key {
			t.Errorf("frontend/index.html references missing i18n key %q", key)
		}
	}

	// 3. No stale "Step 4" copy or 10-char Linux admin password hints across any of the 11 locales
	for _, lang := range cat.Languages() {
		cm := cat.T(lang.Code, "step2.cacheMissing")
		for _, bad := range []string{"Step 4", "Paso 4", "étape 4", "Βήμα 4", "第 4 步", "चरण 4", "الخطوة 4", "ধাপ ৪", "Passo 4", "шаге 4", "مرحلہ 4"} {
			if strings.Contains(cm, bad) {
				t.Errorf("locale %s step2.cacheMissing still contains stale 4-step reference %q: %q", lang.Code, bad, cm)
			}
		}
		for _, k := range []string{"step3.linuxPassHint", "step3.errLinuxPass"} {
			v := cat.T(lang.Code, k)
			wantDigit := "12"
			if lang.Code == "bn" {
				wantDigit = "১২"
			}
			if !strings.Contains(v, wantDigit) {
				t.Errorf("locale %s %s must specify %s-char Linux admin password minimum, got %q", lang.Code, k, wantDigit, v)
			}
		}
	}

	// 4. Main window height must fit cleanly on 1366x768 displays
	mainGo, err := os.ReadFile("../main.go")
	if err != nil {
		t.Fatalf("read ../main.go: %v", err)
	}
	if !strings.Contains(string(mainGo), "Height:    720,") || !strings.Contains(string(mainGo), "MinHeight: 600,") {
		t.Fatal("oscar-imager/main.go must use Height: 720, MinHeight: 600 for 1366x768 display fit")
	}
}
