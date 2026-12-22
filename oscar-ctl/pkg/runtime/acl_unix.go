//go:build !windows

package runtime

import "os"

// ProtectSecretPath is a no-op on Unix where POSIX permissions (0700/0600/0400)
// and ownership enforce secret boundaries.
func ProtectSecretPath(_ string, _ string) error {
	return nil
}

// ChownBestEffort attempts os.Chown on Unix (used for container UID/GID 10001/10002)
// without ever weakening POSIX permissions on EPERM.
func ChownBestEffort(path string, uid, gid int) error {
	return os.Chown(path, uid, gid)
}
