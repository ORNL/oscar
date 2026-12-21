package imager

import (
	"archive/zip"
	"io"
	"os"
	"path/filepath"
	"strings"
)

const maxBundleTemplateFileBytes = 2 * 1024 * 1024

// extractTemplatesFromOfflineBundle safely inspects a verified OSCAR offline bundle ZIP
// for `ubuntu/autoinstall/*`, `ubuntu/oscar-installer-lib.py`, and `ubuntu/locales/*.json`
// into a private 0700 temp directory. This allows an older installed OSCAR Imager app to
// automatically adopt newer autoinstall templates and locales shipped inside future OSCAR
// releases without needing to reinstall the Imager binary itself.
//
// Returns ("", nil) when bundlePath is empty or contains no templates (caller gracefully
// falls back to the compiled-in embedded templates).
func extractTemplatesFromOfflineBundle(bundlePath string) (string, error) {
	if strings.TrimSpace(bundlePath) == "" {
		return "", nil
	}
	zr, err := zip.OpenReader(bundlePath)
	if err != nil {
		return "", nil
	}
	defer zr.Close()

	allowedTemplates := map[string]bool{}
	for _, name := range EmbeddedTemplateNames {
		allowedTemplates[name] = true
	}

	tmpDir, err := os.MkdirTemp("", "oscar-bundle-tpl-*")
	if err != nil {
		return "", err
	}
	_ = os.Chmod(tmpDir, 0o700)
	localesDir := filepath.Join(tmpDir, "locales")

	extracted := 0
	for _, zf := range zr.File {
		if zf.FileInfo().IsDir() || zf.Mode()&os.ModeSymlink != 0 {
			continue
		}
		if zf.UncompressedSize64 > maxBundleTemplateFileBytes {
			continue
		}
		clean := filepath.ToSlash(filepath.Clean(zf.Name))
		if strings.HasPrefix(clean, "/") || strings.Contains(clean, "..") {
			continue
		}

		// Strip leading top-level release directory (e.g. oscar-4.8.0-ubuntu-x86_64-offline-full/)
		rel := clean
		if idx := strings.Index(rel, "/ubuntu/"); idx >= 0 {
			rel = rel[idx+1:]
		}

		var dst string
		switch {
		case strings.HasPrefix(rel, "ubuntu/autoinstall/"):
			base := strings.TrimPrefix(rel, "ubuntu/autoinstall/")
			if !strings.Contains(base, "/") && allowedTemplates[base] {
				dst = filepath.Join(tmpDir, base)
			}
		case rel == "ubuntu/oscar-installer-lib.py":
			dst = filepath.Join(tmpDir, "oscar-installer-lib.py")
		case strings.HasPrefix(rel, "ubuntu/locales/") && strings.HasSuffix(rel, ".json"):
			base := strings.TrimPrefix(rel, "ubuntu/locales/")
			if !strings.Contains(base, "/") && len(base) <= 32 {
				_ = os.MkdirAll(localesDir, 0o700)
				dst = filepath.Join(localesDir, base)
			}
		}
		if dst == "" {
			continue
		}

		rc, err := zf.Open()
		if err != nil {
			continue
		}
		data, rerr := io.ReadAll(io.LimitReader(rc, maxBundleTemplateFileBytes+1))
		_ = rc.Close()
		if rerr != nil || len(data) > maxBundleTemplateFileBytes {
			continue
		}
		if err := os.WriteFile(dst, data, 0o600); err == nil {
			extracted++
		}
	}

	if extracted == 0 {
		_ = os.RemoveAll(tmpDir)
		return "", nil
	}
	return tmpDir, nil
}
