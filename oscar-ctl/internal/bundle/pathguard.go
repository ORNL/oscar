package bundle

import (
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strings"
)

// AssertNoSymlinkComponents verifies that every existing ancestor and the target path itself
// contains no symbolic link (or Windows reparse point) components and that parent components
// are directories. Exact parity with verify-bundle.{sh,ps1}.
func AssertNoSymlinkComponents(targetPath string) error {
	abs, err := filepath.Abs(targetPath)
	if err != nil {
		return err
	}
	cleaned := filepath.Clean(abs)
	vol := filepath.VolumeName(cleaned)
	rest := strings.TrimPrefix(cleaned, vol)
	rest = strings.TrimLeft(rest, string(os.PathSeparator))

	current := vol
	if current == "" {
		current = string(os.PathSeparator)
	} else {
		current += string(os.PathSeparator)
	}

	if rest == "" {
		return nil
	}
	parts := strings.Split(rest, string(os.PathSeparator))
	for i, part := range parts {
		if part == "" {
			continue
		}
		current = filepath.Join(current, part)
		fi, err := os.Lstat(current)
		if err != nil {
			if errors.Is(err, os.ErrNotExist) {
				return fmt.Errorf("bundle path component does not exist: %s", current)
			}
			return err
		}
		if fi.Mode()&os.ModeSymlink != 0 {
			return fmt.Errorf("bundle path contains a symbolic-link component: %s", current)
		}
		if i < len(parts)-1 && !fi.IsDir() {
			return fmt.Errorf("bundle path component is not a directory: %s", current)
		}
	}
	return nil
}

// AssertNoSymlinkDir ensures root is an existing real directory with no symlinked ancestors.
func AssertNoSymlinkDir(root string) error {
	if err := AssertNoSymlinkComponents(root); err != nil {
		return err
	}
	fi, err := os.Lstat(root)
	if err != nil {
		return err
	}
	if !fi.IsDir() {
		return fmt.Errorf("bundle path is not a directory: %s", root)
	}
	return nil
}
