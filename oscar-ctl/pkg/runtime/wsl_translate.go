package runtime

import (
	"os"
	"regexp"
	"sort"
	"strings"
)

var (
	winDrivePrefixRe = regexp.MustCompile(`^([A-Za-z]):([\\/].*)?$`)
	winDriveSlashRe  = regexp.MustCompile(`^[A-Za-z]:[\\/]`)
	winVolFlagValRe  = regexp.MustCompile(`^([A-Za-z]:[\\/][^:]*):(.*)$`)
	winVolEqFlagRe   = regexp.MustCompile(`^(--volume|-v)=([A-Za-z]:[\\/][^:]*):(.*)$`)
	winPathEqFlagRe  = regexp.MustCompile(`^(--env-file|--file|--project-directory|--config|--input|--output)=([A-Za-z]:[\\/].*)$`)
	envKeyIdentifier = regexp.MustCompile(`^[A-Za-z_][A-Za-z0-9_]*$`)
)

// wslKnownPathKeys matches the exact 12 path-valued .env keys in
// dist/release/oscar-windows-runtime.ps1:498-504 & 538-544.
var wslKnownPathKeys = map[string]bool{
	"OSCAR_ARCHIVE_DIR":           true,
	"OSCAR_BACKUP_DIR":            true,
	"OSCAR_WAL_ARCHIVE_DIR":       true,
	"OSCAR_SECRETS_DIR":           true,
	"OSCAR_TLS_DIR":               true,
	"OSCAR_HOST_IPC_DIR":          true,
	"TUNNEL_STATE_DIR":            true,
	"TUNNEL_AUTH_KEY_FILE":        true,
	"OSCAR_SANDBOX_RUNTIME_DIR":   true,
	"OSCAR_SANDBOX_TLS_CERT_FILE": true,
	"OSCAR_SANDBOX_TLS_KEY_FILE":  true,
	"OSCAR_RPM_PROXY_CONFIG_FILE": true,
}

// wslForwardEnvKeys matches the exact 29 caller-set override keys forwarded into
// WSL Compose invocations in dist/release/oscar-windows-runtime.ps1:572-580.
var wslForwardEnvKeys = []string{
	"OSCAR_VERSION", "OSCAR_TIMEZONE", "OSCAR_HTTPS_PORT", "OSCAR_POSTGIS_PLATFORM", "OSCAR_JAVA_OPTS",
	"OSCAR_ARCHIVE_DIR", "OSCAR_BACKUP_DIR", "OSCAR_WAL_ARCHIVE_DIR",
	"OSCAR_SECRETS_DIR", "OSCAR_TLS_DIR", "OSCAR_HOST_IPC_DIR", "OSCAR_WEBAUTHN_RP_ID",
	"OSCAR_SANDBOX_PORT", "OSCAR_SANDBOX_RUNTIME_DIR", "OSCAR_SANDBOX_TLS_CERT_FILE", "OSCAR_SANDBOX_TLS_KEY_FILE",
	"OSCAR_SANDBOX_INITIAL_TRACK", "OSCAR_SANDBOX_JAVA_OPTS", "OSCAR_SANDBOX_STARTED_EPOCH_SEC", "OSCAR_SANDBOX_TTL_MINUTES",
	"TUNNEL_DOMAIN", "TUNNEL_SERVICE", "TUNNEL_LOGIN_URL", "TUNNEL_AUTH_KEY_FILE", "TUNNEL_STATE_DIR",
	"OSCAR_RPM_PROXY_CONFIG_FILE", "OSCAR_RPM_PROXY_STATUS_CHECK_HOST", "OSCAR_RPM_PROXY_STATUS_PORT", "OSCAR_RPM_PROXY_WATCHDOG_SECONDS",
}

// WindowsToWSLPath converts Windows drive paths (`C:\Users\foo\oscar`, `C:`) into
// WSL 2 mount paths (`/mnt/c/Users/foo/oscar`, `/mnt/c`).
// Matches Convert-WindowsPathToWslPath in oscar-windows-runtime.ps1:406-415.
func WindowsToWSLPath(winPath string) string {
	if strings.TrimSpace(winPath) == "" {
		return winPath
	}
	m := winDrivePrefixRe.FindStringSubmatch(winPath)
	if len(m) == 0 {
		return winPath
	}
	drive := strings.ToLower(m[1])
	rest := strings.ReplaceAll(m[2], "\\", "/")
	if rest == "" {
		return "/mnt/" + drive
	}
	return "/mnt/" + drive + rest
}

// ConvertDockerArgsForWsl translates Windows drive paths in Docker & Compose CLI
// arguments to WSL /mnt/<drive>/... paths.
// Exact parity with Convert-DockerArgsForWsl (oscar-windows-runtime.ps1:417-487).
func ConvertDockerArgsForWsl(dockerArgs []string) []string {
	subCmd := detectDockerSubcommand(dockerArgs)
	isLoad := subCmd == "load"
	isSave := subCmd == "save"
	isCp := subCmd == "cp"
	isBuild := subCmd == "build"

	out := make([]string, 0, len(dockerArgs))
	inVolumeFlag := false
	inPathFlag := false

	for idx, tok := range dockerArgs {
		if inVolumeFlag {
			inVolumeFlag = false
			if m := winVolFlagValRe.FindStringSubmatch(tok); len(m) == 3 {
				out = append(out, WindowsToWSLPath(m[1])+":"+m[2])
			} else {
				out = append(out, tok)
			}
			continue
		}
		if inPathFlag {
			inPathFlag = false
			out = append(out, WindowsToWSLPath(tok))
			continue
		}
		if tok == "-v" || tok == "--volume" {
			inVolumeFlag = true
			out = append(out, tok)
			continue
		}
		if m := winVolEqFlagRe.FindStringSubmatch(tok); len(m) == 4 {
			out = append(out, m[1]+"="+WindowsToWSLPath(m[2])+":"+m[3])
			continue
		}
		if tok == "--env-file" || tok == "--file" || tok == "-f" || tok == "--project-directory" || tok == "--config" ||
			(isLoad && (tok == "--input" || tok == "-i")) ||
			(isSave && (tok == "--output" || tok == "-o")) {
			inPathFlag = true
			out = append(out, tok)
			continue
		}
		if m := winPathEqFlagRe.FindStringSubmatch(tok); len(m) == 3 {
			out = append(out, m[1]+"="+WindowsToWSLPath(m[2]))
			continue
		}
		if (isCp || isBuild) && idx >= 1 && winDriveSlashRe.MatchString(tok) {
			out = append(out, WindowsToWSLPath(tok))
			continue
		}
		out = append(out, tok)
	}
	return out
}

func detectDockerSubcommand(dockerArgs []string) string {
	skipNext := false
	for _, st := range dockerArgs {
		if skipNext {
			skipNext = false
			continue
		}
		switch st {
		case "--config", "-H", "--host", "--context", "-c", "-l", "--log-level":
			skipNext = true
			continue
		}
		if strings.HasPrefix(st, "-") {
			continue
		}
		return st
	}
	return ""
}

// ConvertOscarEnvPathValueForWsl translates a single .env or caller-override value
// into a WSL-compatible path when it carries a Windows drive prefix or belongs to
// one of OSCAR's 12 path-valued environment keys.
// Exact parity with Convert-OscarEnvPathValueForWsl (oscar-windows-runtime.ps1:489-509).
func ConvertOscarEnvPathValueForWsl(key, rawValue string) string {
	if rawValue == "" {
		return rawValue
	}
	val := rawValue
	if len(val) >= 2 && ((val[0] == '"' && val[len(val)-1] == '"') || (val[0] == '\'' && val[len(val)-1] == '\'')) {
		val = val[1 : len(val)-1]
	}
	if winDriveSlashRe.MatchString(val) {
		return WindowsToWSLPath(val)
	}
	if wslKnownPathKeys[key] && strings.Contains(val, "\\") {
		return strings.ReplaceAll(val, "\\", "/")
	}
	return val
}

// WSLComposeEnvOverrides inspects raw (pre-translation) Docker Compose arguments,
// translates any Windows drive/backslash paths declared in referenced `--env-file`
// files, merges caller-supplied forwardable env overrides (such as tunnel overlay
// variables), and returns sorted `KEY=VAL` pairs suitable for `wsl.exe ... -- env ... docker`.
// Exact parity with Get-WslComposeEnvOverrides (oscar-windows-runtime.ps1:511-596).
func WSLComposeEnvOverrides(rawDockerArgs []string, callerEnv map[string]string) []string {
	if detectDockerSubcommand(rawDockerArgs) != "compose" {
		return nil
	}

	var envFiles []string
	for i := 0; i < len(rawDockerArgs); i++ {
		tok := rawDockerArgs[i]
		if tok == "--env-file" && i+1 < len(rawDockerArgs) {
			envFiles = append(envFiles, rawDockerArgs[i+1])
			i++
		} else if strings.HasPrefix(tok, "--env-file=") {
			envFiles = append(envFiles, strings.TrimPrefix(tok, "--env-file="))
		}
	}

	overrides := map[string]string{}
	for _, ef := range envFiles {
		ef = strings.TrimSpace(ef)
		if ef == "" {
			continue
		}
		raw, err := os.ReadFile(ef)
		if err != nil {
			continue
		}
		for _, line := range strings.Split(string(raw), "\n") {
			t := strings.TrimSpace(strings.TrimSuffix(line, "\r"))
			if t == "" || strings.HasPrefix(t, "#") {
				continue
			}
			eq := strings.IndexByte(t, '=')
			if eq <= 0 {
				continue
			}
			k := strings.TrimSpace(t[:eq])
			if !envKeyIdentifier.MatchString(k) {
				continue
			}
			rawVal := strings.TrimSpace(t[eq+1:])
			unquoted := rawVal
			if len(unquoted) >= 2 && ((unquoted[0] == '"' && unquoted[len(unquoted)-1] == '"') || (unquoted[0] == '\'' && unquoted[len(unquoted)-1] == '\'')) {
				unquoted = unquoted[1 : len(unquoted)-1]
			}
			if winDriveSlashRe.MatchString(unquoted) || (wslKnownPathKeys[k] && strings.Contains(unquoted, "\\")) {
				overrides[k] = ConvertOscarEnvPathValueForWsl(k, rawVal)
			}
		}
	}

	if callerEnv != nil {
		for _, fk := range wslForwardEnvKeys {
			if val, ok := callerEnv[fk]; ok && val != "" {
				overrides[fk] = ConvertOscarEnvPathValueForWsl(fk, val)
			}
		}
	}

	if len(overrides) == 0 {
		return nil
	}
	keys := make([]string, 0, len(overrides))
	for k := range overrides {
		keys = append(keys, k)
	}
	sort.Strings(keys)
	pairs := make([]string, 0, len(keys))
	for _, k := range keys {
		pairs = append(pairs, k+"="+overrides[k])
	}
	return pairs
}
