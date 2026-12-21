package backend

import (
	"os"
	"reflect"
	"strings"
	"testing"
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
