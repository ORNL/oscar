//go:build !windows

package runtime

import (
	"fmt"
	"io"
	"os"
	"path/filepath"
	"syscall"
)

func checkFileInfoNotLink(path string, fi os.FileInfo) error {
	if fi.Mode()&os.ModeSymlink != 0 {
		return fmt.Errorf("path must not traverse symbolic links: %s", path)
	}
	return nil
}

// ReadRegularFileBounded opens path with O_NOFOLLOW, verifies it is a regular file
// and does not exceed maxBytes, and returns its contents.
func ReadRegularFileBounded(path string, maxBytes int64) ([]byte, error) {
	if err := AssertNoSymlinkComponents(filepath.Dir(path)); err != nil {
		return nil, err
	}
	fd, err := syscall.Open(path, syscall.O_RDONLY|syscall.O_NOFOLLOW|syscall.O_CLOEXEC, 0)
	if err != nil {
		return nil, err
	}
	f := os.NewFile(uintptr(fd), path)
	defer f.Close()

	fi, err := f.Stat()
	if err != nil {
		return nil, err
	}
	if !fi.Mode().IsRegular() {
		return nil, fmt.Errorf("path is not a regular file: %s", path)
	}
	if maxBytes > 0 && fi.Size() > maxBytes {
		return nil, fmt.Errorf("file %s exceeds maximum allowed size (%d > %d bytes)", path, fi.Size(), maxBytes)
	}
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
