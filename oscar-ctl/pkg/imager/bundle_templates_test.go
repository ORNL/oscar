package imager

import (
	"archive/zip"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func TestExtractTemplatesFromOfflineBundleOverridesEmbedded(t *testing.T) {
	tmp := t.TempDir()
	zipPath := filepath.Join(tmp, "oscar-4.9.0-ubuntu-x86_64-offline-full.zip")

	f, err := os.Create(zipPath)
	if err != nil {
		t.Fatal(err)
	}
	zw := zip.NewWriter(f)
	add := func(name, content string) {
		w, err := zw.Create(name)
		if err != nil {
			t.Fatal(err)
		}
		_, _ = w.Write([]byte(content))
	}
	add("oscar-4.9.0-ubuntu-x86_64-offline-full/ubuntu/autoinstall/user-data.yaml", "# future-4.9.0-template\n")
	add("oscar-4.9.0-ubuntu-x86_64-offline-full/ubuntu/oscar-installer-lib.py", "# future-installer-lib\n")
	add("oscar-4.9.0-ubuntu-x86_64-offline-full/ubuntu/locales/en.json", `{"meta":{"code":"en"}}`)
	// Ensure path-traversal entries inside a malicious zip are ignored
	add("../evil/user-data.yaml", "pwned")
	_ = zw.Close()
	_ = f.Close()

	tplDir, err := extractTemplatesFromOfflineBundle(zipPath)
	if err != nil || tplDir == "" {
		t.Fatalf("extractTemplatesFromOfflineBundle failed: dir=%q err=%v", tplDir, err)
	}
	defer os.RemoveAll(tplDir)

	got, err := loadTemplateFile(tplDir, "user-data.yaml")
	if err != nil || !strings.Contains(string(got), "future-4.9.0-template") {
		t.Fatalf("expected bundle-extracted user-data.yaml, got %q err=%v", string(got), err)
	}
	// Missing file in bundle must still gracefully fall back to compiled-in embedded template!
	meta, err := loadTemplateFile(tplDir, "meta-data")
	if err != nil || len(meta) == 0 {
		t.Fatalf("expected embedded fallback for meta-data, got err=%v", err)
	}
	if _, err := os.Stat(filepath.Join(tplDir, "locales", "en.json")); err != nil {
		t.Fatalf("expected bundle locale en.json extracted: %v", err)
	}
}
