package i18n

import (
	"bytes"
	"os"
	"path/filepath"
	"sort"
	"testing"
)

func TestEmbeddedElevenLocalesParityAndSync(t *testing.T) {
	cat, err := LoadEmbedded()
	if err != nil {
		t.Fatalf("LoadEmbedded failed: %v", err)
	}

	langs := cat.Languages()
	if len(langs) != 11 {
		t.Fatalf("expected 11 OSCAR languages, got %d", len(langs))
	}

	expectedCodes := []string{"en", "es", "fr", "el", "zh", "hi", "ar", "bn", "pt", "ru", "ur"}
	for _, code := range expectedCodes {
		if !cat.HasLanguage(code) {
			t.Fatalf("missing expected language %q", code)
		}
	}
	if !cat.IsRTL("ar") || !cat.IsRTL("ur") {
		t.Fatal("ar and ur must be RTL")
	}
	if cat.IsRTL("en") || cat.IsRTL("zh") || cat.IsRTL("hi") {
		t.Fatal("en, zh, hi must be LTR")
	}

	// Enforce 100% recursive key parity across all 11 languages against en.json
	enKeys := sortedKeys(cat.flatKey["en"])
	if len(enKeys) < 50 {
		t.Fatalf("unexpectedly small en.json key count: %d", len(enKeys))
	}
	for _, code := range expectedCodes {
		if code == "en" {
			continue
		}
		got := cat.flatKey[code]
		for _, k := range enKeys {
			if _, ok := got[k]; !ok {
				t.Errorf("locale %s.json is missing key %q present in en.json", code, k)
			}
		}
		for k := range got {
			if _, ok := cat.flatKey["en"][k]; !ok {
				t.Errorf("locale %s.json has extra key %q not present in en.json", code, k)
			}
		}
	}

	// Enforce byte-for-byte sync between embedded locales and dist/release/ubuntu/locales/*.json
	canonicalDir := filepath.Join("..", "..", "..", "dist", "release", "ubuntu", "locales")
	if _, err := os.Stat(canonicalDir); err == nil {
		files := append([]string{"index"}, expectedCodes...)
		for _, base := range files {
			name := base + ".json"
			embBytes, err := embeddedLocales.ReadFile("locales/" + name)
			if err != nil {
				t.Fatalf("read embedded %s: %v", name, err)
			}
			diskBytes, err := os.ReadFile(filepath.Join(canonicalDir, name))
			if err != nil {
				t.Fatalf("read canonical %s: %v", name, err)
			}
			if !bytes.Equal(embBytes, diskBytes) {
				t.Errorf("embedded oscar-ctl/internal/i18n/locales/%s drifted from dist/release/ubuntu/locales/%s", name, name)
			}
		}
	}

	// Verify translation lookup + fallback
	if got := cat.T("es", "step1.serverTitle"); got == "" || got == "step1.serverTitle" {
		t.Fatalf("unexpected Spanish lookup for step1.serverTitle: %q", got)
	}
	if got := cat.T("zz-unknown", "step1.serverTitle"); got != cat.T("en", "step1.serverTitle") {
		t.Fatalf("expected English fallback for unknown language, got %q", got)
	}

	// Verify environment language detection
	t.Setenv("OSCAR_INSTALLER_LANG", "ar_EG.UTF-8")
	if detected := cat.DetectSystemLanguage(); detected != "ar" {
		t.Fatalf("expected detected language ar, got %q", detected)
	}
}

func sortedKeys(m map[string]string) []string {
	out := make([]string, 0, len(m))
	for k := range m {
		out = append(out, k)
	}
	sort.Strings(out)
	return out
}
