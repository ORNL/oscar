//go:build windows

package runtime

import (
	"context"
	"fmt"
	"os"
	"os/exec"
	"os/user"
	"path/filepath"
	"strings"
	"time"
)

// ProtectSecretPath locks down NTFS DACLs on path using icacls.exe with exact
// H-9 parity to Protect-OscarSecretPath (oscar-remote-access.ps1:35-75) and
// Protect-DeploymentFiles (oscar-setup.ps1:1178-1233).
// dockerUsersAccess must be "None", "RX", or "F".
func ProtectSecretPath(path string, dockerUsersAccess string) error {
	if strings.TrimSpace(path) == "" {
		return nil
	}
	fi, err := os.Lstat(path)
	if err != nil {
		if os.IsNotExist(err) {
			return nil
		}
		return err
	}
	if err := CheckPathIsSafeFile(path); fi.Mode().IsRegular() && err != nil {
		return err
	}
	if fi.IsDir() {
		if err := CheckPathIsSafeDir(path); err != nil {
			return err
		}
	}

	inherit := ""
	if fi.IsDir() {
		inherit = "(OI)(CI)"
	}

	grants := []string{
		path,
		"/inheritance:r",
		"/grant:r",
		"*S-1-5-18:" + inherit + "F",
		"*S-1-5-32-544:" + inherit + "F",
	}

	if !IsPrivilegedHost() {
		if u, uerr := user.Current(); uerr == nil && strings.HasPrefix(u.Uid, "S-1-") {
			grants = append(grants, "*"+u.Uid+":"+inherit+"F")
		}
	}

	access := strings.ToUpper(strings.TrimSpace(dockerUsersAccess))
	if access == "RX" || access == "F" {
		if hasWindowsDockerUsersGroup() {
			grants = append(grants, "docker-users:"+inherit+access)
		}
	}
	grants = append(grants, "/Q")

	icacls := filepath.Join(os.Getenv("SystemRoot"), `System32\icacls.exe`)
	if _, serr := os.Stat(icacls); serr != nil {
		icacls = "icacls.exe"
	}
	ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
	defer cancel()
	cmd := exec.CommandContext(ctx, icacls, grants...)
	cmd.Stdin = nil
	if out, err := cmd.CombinedOutput(); err != nil {
		return fmt.Errorf("icacls.exe failed protecting %s: %w (%s)", path, err, strings.TrimSpace(string(out)))
	}
	return nil
}

func hasWindowsDockerUsersGroup() bool {
	netExe := filepath.Join(os.Getenv("SystemRoot"), `System32\net.exe`)
	if _, serr := os.Stat(netExe); serr != nil {
		netExe = "net.exe"
	}
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	cmd := exec.CommandContext(ctx, netExe, "localgroup", "docker-users")
	cmd.Stdin = nil
	return cmd.Run() == nil
}

// ChownBestEffort is a no-op on Windows (NTFS ACLs are enforced via ProtectSecretPath).
func ChownBestEffort(_ string, _, _ int) error {
	return nil
}
