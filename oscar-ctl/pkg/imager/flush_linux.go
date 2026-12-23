//go:build linux && (amd64 || arm64)

package imager

import (
	"os"
	"syscall"
)

const posixFadvDontNeed = 4

// syncAndDropPageCache flushes dirty pages for f to physical storage and advises
// the Linux kernel to evict them from the page cache so USB write progress reflects
// real hardware throughput and subsequent read-back SHA-256 reads physical flash.
func syncAndDropPageCache(f *os.File) error {
	if err := f.Sync(); err != nil {
		return err
	}
	_, _, _ = syscall.Syscall6(syscall.SYS_FADVISE64, f.Fd(), 0, 0, posixFadvDontNeed, 0, 0)
	return nil
}

// dropFilePageCache advises the Linux kernel to drop cached pages for path before
// read-back SHA-256 verification so verification reads from physical media.
func dropFilePageCache(path string) {
	f, err := os.Open(path)
	if err != nil {
		return
	}
	defer f.Close()
	_, _, _ = syscall.Syscall6(syscall.SYS_FADVISE64, f.Fd(), 0, 0, posixFadvDontNeed, 0, 0)
}
