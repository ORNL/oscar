//go:build !windows

package lifecycle

import "context"

// StopWslKeepalive is a no-op on non-Windows platforms.
func StopWslKeepalive(_ context.Context, _ bool) error {
	return nil
}
