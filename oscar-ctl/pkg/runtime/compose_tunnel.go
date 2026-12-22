package runtime

import (
	"os"
	"path/filepath"
	"strings"
)

// TunnelOverlay captures dynamic compose.tunnel.yaml and OSCAR_WEBAUTHN_RP_ID
// bindings derived from <storageRoot>/remote-access/tunnel.env.
// Matches oscar-setup.sh:1640-1691 and oscar-setup.ps1:1621-1671.
type TunnelOverlay struct {
	Enabled            bool
	Domain             string
	Service            string
	LoginURL           string
	AuthKeyFile        string
	StateDir           string
	WebAuthnRPID       string
	AttachComposeFile  bool
	AppendCoreServices bool
	ExtraEnv           map[string]string
}

// ResolveTunnelComposeOverlay inspects .env and <storageRoot>/remote-access/tunnel.env
// to compute OSCAR_WEBAUTHN_RP_ID and optional compose.tunnel.yaml attachment on `compose up`.
func ResolveTunnelComposeOverlay(releaseDir string, composeFiles []string, composeArgs []string) TunnelOverlay {
	ov := TunnelOverlay{
		ExtraEnv: map[string]string{
			"OSCAR_WEBAUTHN_RP_ID": "",
		},
	}

	// Only apply standard stack tunnel overlay when running the main compose.yaml stack.
	if !isMainStackCompose(composeFiles) {
		return ov
	}

	storageRoot := ResolveStorageRoot(releaseDir)
	remoteAccessDir := filepath.Join(storageRoot, "remote-access")
	tunnelEnvPath := filepath.Join(remoteAccessDir, "tunnel.env")
	raw, err := ReadRegularFileBounded(tunnelEnvPath, 65536)
	if err != nil {
		return ov
	}

	kv := parseSimpleKeyValues(string(raw))
	if kv["TUNNEL_ENABLED"] != "true" {
		return ov
	}
	ov.Enabled = true
	ov.Domain = kv["TUNNEL_DOMAIN"]
	ov.Service = kv["TUNNEL_SERVICE"]
	ov.LoginURL = kv["TUNNEL_LOGIN_URL"]
	ov.AuthKeyFile = kv["TUNNEL_AUTH_KEY_FILE"]
	ov.StateDir = kv["TUNNEL_STATE_DIR"]
	if ov.Domain != "" {
		ov.WebAuthnRPID = ov.Domain
		ov.ExtraEnv["OSCAR_WEBAUTHN_RP_ID"] = ov.Domain
	}

	tunnelCompose := filepath.Join(releaseDir, "compose.tunnel.yaml")
	if len(composeArgs) > 0 && composeArgs[0] == "up" && ov.Domain != "" && ov.Service != "" {
		if fi, err := os.Stat(tunnelCompose); err == nil && !fi.IsDir() {
			if ov.LoginURL == "" {
				ov.LoginURL = "https://vpn." + ov.Domain
			}
			if ov.AuthKeyFile == "" {
				ov.AuthKeyFile = filepath.Join(remoteAccessDir, "tunnel-auth-key.txt")
			}
			if ov.StateDir == "" {
				ov.StateDir = filepath.Join(remoteAccessDir, "state")
			}
			// Match oscar-setup.ps1:1664-1665 forward-slash normalization for Docker Desktop bind mounts.
			ov.AuthKeyFile = strings.ReplaceAll(ov.AuthKeyFile, `\`, "/")
			ov.StateDir = strings.ReplaceAll(ov.StateDir, `\`, "/")
			ov.AttachComposeFile = true
			ov.ExtraEnv["TUNNEL_DOMAIN"] = ov.Domain
			ov.ExtraEnv["TUNNEL_SERVICE"] = ov.Service
			ov.ExtraEnv["TUNNEL_LOGIN_URL"] = ov.LoginURL
			ov.ExtraEnv["TUNNEL_AUTH_KEY_FILE"] = ov.AuthKeyFile
			ov.ExtraEnv["TUNNEL_STATE_DIR"] = ov.StateDir
			if !composeUpHasExplicitServices(composeArgs) {
				ov.AppendCoreServices = true
			}
		}
	}
	return ov
}

// ResolveStorageRoot determines the sibling oscar-storage directory matching
// oscar-setup.sh:1645-1650 and oscar-setup.ps1:1628-1629.
func ResolveStorageRoot(releaseDir string) string {
	if ef, err := LoadEnvFile(filepath.Join(releaseDir, ".env")); err == nil {
		archiveDir := strings.TrimSpace(ef.Get("OSCAR_ARCHIVE_DIR", ""))
		if archiveDir != "" && (filepath.IsAbs(archiveDir) || winDriveSlashRe.MatchString(archiveDir)) {
			// Handle Windows paths even when unit-tested on Linux.
			if winDriveSlashRe.MatchString(archiveDir) {
				clean := strings.TrimRight(archiveDir, `\/`)
				idx := strings.LastIndexAny(clean, `\/`)
				if idx > 2 {
					return clean[:idx]
				}
			}
			return filepath.Dir(archiveDir)
		}
	}
	return filepath.Join(filepath.Dir(releaseDir), "oscar-storage")
}

func isMainStackCompose(composeFiles []string) bool {
	if len(composeFiles) == 0 {
		return true
	}
	hasMain := false
	for _, f := range composeFiles {
		base := filepath.Base(f)
		if base == "compose.tunnel.yaml" || base == "compose.sandbox.yaml" || base == "compose.academy.yaml" || base == "compose.rpm-proxy.yaml" {
			return false
		}
		if base == "compose.yaml" {
			hasMain = true
		}
	}
	return hasMain
}

// composeUpHasExplicitServices reports whether `compose up ...` names explicit services,
// matching compose_up_has_explicit_services (oscar-setup.sh:1600-1635) and
// Test-ComposeUpHasExplicitServices (oscar-setup.ps1:1580-1605).
func composeUpHasExplicitServices(args []string) bool {
	if len(args) == 0 || args[0] != "up" {
		return false
	}
	valueFlags := map[string]bool{
		"--attach": true, "--no-attach": true, "--scale": true,
		"--timeout": true, "-t": true, "--wait-timeout": true,
		"--exit-code-from": true, "--pull": true, "--watch": false,
	}
	for i := 1; i < len(args); i++ {
		a := args[i]
		if a == "--" {
			return i+1 < len(args)
		}
		if valueFlags[a] {
			i++
			continue
		}
		if strings.HasPrefix(a, "-") {
			continue
		}
		return true
	}
	return false
}

func parseSimpleKeyValues(raw string) map[string]string {
	out := map[string]string{}
	for _, line := range strings.Split(raw, "\n") {
		line = strings.TrimSuffix(line, "\r")
		trimmed := strings.TrimSpace(line)
		if trimmed == "" || strings.HasPrefix(trimmed, "#") {
			continue
		}
		k, v, ok := strings.Cut(line, "=")
		if !ok {
			continue
		}
		k = strings.TrimSpace(k)
		if _, exists := out[k]; !exists {
			out[k] = strings.TrimSpace(v)
		}
	}
	return out
}
