//go:build windows

package hostadmin

import (
	"os"
	"path/filepath"
	"testing"
)

func TestShredAndUnlinkRegularAndReadOnlySafeFile(t *testing.T) {
	dir := t.TempDir()
	secret := filepath.Join(dir, "secret.key")
	if err := os.WriteFile(secret, []byte("TOP-SECRET-KEY-MATERIAL"), 0o400); err != nil {
		t.Fatal(err)
	}
	shredAndUnlink(secret)
	if _, err := os.Lstat(secret); !os.IsNotExist(err) {
		t.Fatalf("expected secret file unlinked, err=%v", err)
	}
}

func TestShredAndUnlinkRefusesSymlinkChmodOrOverwrite(t *testing.T) {
	dir := t.TempDir()
	target := filepath.Join(dir, "readonly-target.txt")
	const origContent = "DO-NOT-TOUCH"
	if err := os.WriteFile(target, []byte(origContent), 0o444); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = os.Chmod(target, 0o600) })

	link := filepath.Join(dir, "link.txt")
	if err := os.Symlink(target, link); err != nil {
		t.Skipf("symlink creation unavailable in this environment: %v", err)
	}
	shredAndUnlink(link)

	// Link should be removed, target must remain read-only and untouched
	if _, err := os.Lstat(link); !os.IsNotExist(err) {
		t.Fatalf("expected symlink itself unlinked, err=%v", err)
	}
	got, err := os.ReadFile(target)
	if err != nil {
		t.Fatalf("target file disappeared: %v", err)
	}
	if string(got) != origContent {
		t.Fatalf("target overwritten through symlink: got %q", string(got))
	}
	fi, err := os.Stat(target)
	if err != nil {
		t.Fatal(err)
	}
	if fi.Mode().Perm()&0o200 != 0 {
		t.Fatalf("expected read-only target permissions preserved (no Chmod through symlink), got mode %v", fi.Mode())
	}
}
