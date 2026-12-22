//go:build windows

package runtime

import (
	"fmt"
	"io"
	"os"
	"path/filepath"
	"syscall"
)

const winFileAttrReparsePoint = 0x00000400

func checkFileInfoNotLink(path string, fi os.FileInfo) error {
	if fi.Mode()&os.ModeSymlink != 0 {
		return fmt.Errorf("path must not be a symbolic link or reparse point: %s", path)
	}
	p, err := syscall.UTF16PtrFromString(path)
	if err == nil {
		attrs, aerr := syscall.GetFileAttributes(p)
		if aerr == nil && attrs != syscall.INVALID_FILE_ATTRIBUTES && (attrs&winFileAttrReparsePoint) != 0 {
			return fmt.Errorf("path must not be a reparse point or junction: %s", path)
		}
	}
	return nil
}

// ReadRegularFileBounded verifies path and its parents have no reparse points or
// symlinks, checks that it is a regular file within maxBytes, and reads it safely.
func ReadRegularFileBounded(path string, maxBytes int64) ([]byte, error) {
	if err := AssertNoSymlinkComponents(filepath.Dir(path)); err != nil {
		return nil, err
	}
	fi, err := os.Lstat(path)
	if err != nil {
		return nil, err
	}
	if err := checkFileInfoNotLink(path, fi); err != nil {
		return nil, err
	}
	if !fi.Mode().IsRegular() {
		return nil, fmt.Errorf("path is not a regular file: %s", path)
	}
	if maxBytes > 0 && fi.Size() > maxBytes {
		return nil, fmt.Errorf("file %s exceeds maximum allowed size (%d > %d bytes)", path, fi.Size(), maxBytes)
	}
	f, err := os.Open(path)
	if err != nil {
		return nil, err
	}
	defer f.Close()
	if maxBytes > 0 {
		data, err := io.ReadAll(io.LimitReader(f, maxBytes+1))
		if err != nil {
			return nil, err
		}
		if int64(len(data)) > maxBytes {
			return nil, fmt.Errorf("file %s exceeds maximum allowed size (%d bytes)", path, maxBytes)
		}
		return data, nil
	}
	return io.ReadAll(f)
}
