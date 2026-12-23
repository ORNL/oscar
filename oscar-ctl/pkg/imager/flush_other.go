//go:build !linux || (!amd64 && !arm64)

package imager

import "os"

func syncAndDropPageCache(f *os.File) error {
	return f.Sync()
}

func dropFilePageCache(_ string) {}
