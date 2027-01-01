//go:build !windows

package hosthealth

import "os"

func ensureTrustedWSLStampDir(dir string, _ bool, forWrite bool) (bool, error) {
	if forWrite {
		if err := os.MkdirAll(dir, 0o700); err != nil {
			return false, err
		}
	}
	return true, nil
}
