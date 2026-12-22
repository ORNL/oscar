package runtime

import (
	"fmt"
	"os"
	"path/filepath"
	"runtime"
	"strings"
)

// AssertNoSymlinkComponents walks every existing path component from the filesystem
// root down to targetPath and fails if any traversed component is a symlink/reparse
// point or if an intermediate component is not a directory.
// Matches oscar-host-health.sh:69-83, oscar-ups.sh:69-83, and Assert-NoReparseComponents.
func AssertNoSymlinkComponents(targetPath string) error {
	if strings.TrimSpace(targetPath) == "" {
		return fmt.Errorf("path must not be empty")
	}
	abs, err := filepath.Abs(targetPath)
	if err != nil {
		return err
	}
	clean := filepath.Clean(abs)
	vol := filepath.VolumeName(clean)
	rest := strings.TrimPrefix(clean, vol)
	rest = strings.TrimLeft(rest, `/\`)
	cur := vol + string(filepath.Separator)
	if rest == "" {
		return nil
	}
	parts := strings.FieldsFunc(rest, func(r rune) bool { return r == '/' || r == '\\' })
	for i, part := range parts {
		cur = filepath.Join(cur, part)
		fi, err := os.Lstat(cur)
		if err != nil {
			if os.IsNotExist(err) {
				return nil
			}
			return err
		}
		if err := checkFileInfoNotLink(cur, fi); err != nil {
			if i < len(parts)-1 && isCanonicalMacOSSystemLink(cur) {
				continue
			}
			return err
		}
		if i < len(parts)-1 && !fi.IsDir() {
			return fmt.Errorf("path component is not a directory: %s", cur)
		}
	}
	return nil
}

// CheckPathIsSafeDir ensures path (if it exists) is a real non-symlink/non-reparse directory
// and has no symlink/reparse ancestors.
func CheckPathIsSafeDir(path string) error {
	if err := AssertNoSymlinkComponents(path); err != nil {
		return err
	}
	fi, err := os.Lstat(path)
	if err != nil {
		if os.IsNotExist(err) {
			return nil
		}
		return err
	}
	if err := checkFileInfoNotLink(path, fi); err != nil {
		return err
	}
	if !fi.IsDir() {
		return fmt.Errorf("path must be a directory: %s", path)
	}
	return nil
}

// CheckPathIsSafeFile ensures path (if it exists) is a regular non-symlink/non-reparse file
// and its parent chain contains no symlink/reparse components.
func CheckPathIsSafeFile(path string) error {
	if err := AssertNoSymlinkComponents(filepath.Dir(path)); err != nil {
		return err
	}
	fi, err := os.Lstat(path)
	if err != nil {
		if os.IsNotExist(err) {
			return nil
		}
		return err
	}
	if err := checkFileInfoNotLink(path, fi); err != nil {
		return err
	}
	if !fi.Mode().IsRegular() {
		return fmt.Errorf("path must be a regular file: %s", path)
	}
	return nil
}

// isCanonicalMacOSSystemLink permits macOS's Apple-owned root symlinks
// (/var -> private/var, /tmp -> private/tmp, /etc -> private/etc) when traversed
// as ancestor directories while still rejecting any user-controlled symlink below them.
func isCanonicalMacOSSystemLink(p string) bool {
	if runtime.GOOS != "darwin" {
		return false
	}
	var expected string
	switch p {
	case "/var":
		expected = "private/var"
	case "/tmp":
		expected = "private/tmp"
	case "/etc":
		expected = "private/etc"
	default:
		return false
	}
	target, err := os.Readlink(p)
	return err == nil && target == expected
}
