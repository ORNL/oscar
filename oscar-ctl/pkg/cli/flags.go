// Package cli provides cross-platform flag normalization (POSIX --kebab-case
// and Windows PowerShell -PascalCase) and shell-quote-safe interactive menu parsing.
package cli

import (
	"errors"
	"strings"
	"unicode"
)

// explicitFlagAliases maps legacy PowerShell -PascalCase flags whose wording
// differs slightly from the canonical POSIX --kebab-case flag.
var explicitFlagAliases = map[string]string{
	"-destination":          "--output",
	"-holdid":               "--id",
	"-backupid":             "--backup",
	"-fromcsv":              "--from-csv",
	"-backupkey":            "--backup-key",
	"-backupdir":            "--backup-dir",
	"-backupmode":           "--backup-mode",
	"-archivedir":           "--archive-dir",
	"-tlssan":               "--tls-san",
	"-tlsmode":              "--tls-mode",
	"-certificatepath":      "--certificate",
	"-privatekeypath":       "--private-key",
	"-noautonetworksans":    "--no-auto-network-sans",
	"-addhostsentry":        "--add-hosts-entry",
	"-skiphostsentry":       "--skip-hosts-entry",
	"-listdrives":           "--list-drives",
	"-driveletter":          "--device",
	"-dryrun":               "--dry-run",
	"-minbatterypct":        "--min-battery-pct",
	"-minruntimeseconds":    "--min-runtime-seconds",
	"-storekey":             "--store-key",
	"-idscope":              "--id-scope",
	"-requestedby":          "--requested-by",
	"-rotatekey":            "--rotate-key",
	"-fromarchive":          "--from-archive",
	"-hardenpower":          "--harden-power",
	"-maxsessions":          "--max-sessions",
	"-refreshapt":           "--refresh-apt",
	"-expandlvm":            "--expand-lvm",
	"-configureufw":         "--configure-ufw",
	"-allowrootgui":         "--allow-root-gui",
	"-statusonly":           "--status-only",
	"-ttlseconds":           "--ttl-seconds",
	"-autoshutdown":         "--auto-shutdown",
	"-poweroffhost":         "--poweroff-host",
	"-nohostpoweroff":       "--no-host-poweroff",
	"-purgesnapshot":        "--purge-snapshot",
	"-removesnapshot":       "--remove-snapshot",
	"-batterypct":           "--battery-pct",
	"-runtimeseconds":       "--runtime-seconds",
	"-loadpct":              "--load-pct",
	"-inputvoltage":         "--input-voltage",
	"-upsname":              "--ups-name",
	"-replacebattery":       "--replace-battery",
	"-authkeyfile":          "--auth-key-file",
	"-tokenfile":            "--token-file",
	"-loginurl":             "--login-url",
	"-purgestate":           "--purge-state",
	"-purgetoken":           "--purge-token",
	"-outputpath":           "--output",
	"-passwordstdin":        "--password-stdin",
	"-isopath":              "--iso",
	"-offlinebundlepath":    "--offline-bundle",
	"-disknumber":           "--device",
	"-confirmtoken":         "--confirm",
	"-installprofile":       "--profile",
	"-seeddirectory":        "--seed-dir",
	"-onesheetpdfpath":      "--one-sheet-pdf",
	"-handoverhtmlpath":     "--handover-html",
	"-keyboardlayout":       "--keyboard",
	"-fromzip":              "--from-zip",
	"-backupfirst":          "--backup-first",
	"-allowunsigned":        "--allow-unsigned",
	"-allowdowngrade":       "--allow-downgrade",
	"-compactvhdx":          "--compact-vhdx",
	"-waitforbackupseconds": "--wait-for-backup-seconds",
}

// NormalizeArgs translates PowerShell-style single-dash -PascalCase flags
// (e.g. `-Hostname oscar.local -DryRun -BackupMode single`) into canonical
// POSIX `--kebab-case` flags so existing customer Windows scripts continue
// working unchanged behind `oscar.bat` -> `oscar-ctl`.
//
// Single-letter short flags (`-h`, `-v`, `-f`), negative numbers (`-1`),
// `--` end-of-flags markers, and already-POSIX `--flags` are preserved verbatim.
func NormalizeArgs(args []string) []string {
	out := make([]string, 0, len(args))
	passthrough := false
	for _, a := range args {
		if passthrough {
			out = append(out, a)
			continue
		}
		if a == "--" {
			passthrough = true
			out = append(out, a)
			continue
		}
		if strings.HasPrefix(a, "--") || !strings.HasPrefix(a, "-") || len(a) <= 2 {
			out = append(out, a)
			continue
		}
		// Preserve negative numeric values like -10
		if a[1] >= '0' && a[1] <= '9' {
			out = append(out, a)
			continue
		}
		name, val, hasEq := strings.Cut(a, "=")
		// Also support PowerShell colon syntax like -DryRun:$true
		if !hasEq {
			if n2, v2, hasColon := strings.Cut(a, ":"); hasColon {
				name = n2
				val = strings.TrimPrefix(v2, "$")
				hasEq = true
			}
		}
		lower := strings.ToLower(name)
		var mapped string
		if alias, ok := explicitFlagAliases[lower]; ok {
			mapped = alias
		} else {
			mapped = "--" + pascalToKebab(strings.TrimPrefix(name, "-"))
		}
		if hasEq {
			out = append(out, mapped+"="+val)
		} else {
			out = append(out, mapped)
		}
	}
	return out
}

func pascalToKebab(s string) string {
	if s == "" {
		return ""
	}
	runes := []rune(s)
	var b strings.Builder
	for i, r := range runes {
		if r == '_' {
			b.WriteByte('-')
			continue
		}
		if unicode.IsUpper(r) {
			if i > 0 && runes[i-1] != '-' && runes[i-1] != '_' {
				prevLower := unicode.IsLower(runes[i-1]) || unicode.IsDigit(runes[i-1])
				nextLower := i+1 < len(runes) && unicode.IsLower(runes[i+1])
				if prevLower || nextLower {
					b.WriteByte('-')
				}
			}
			b.WriteRune(unicode.ToLower(r))
		} else {
			b.WriteRune(r)
		}
	}
	return b.String()
}

// ParseMenuLine parses an interactive menu command line supporting single quotes,
// double quotes, and backslash escapes with ZERO shell evaluation or expansion.
func ParseMenuLine(input string) ([]string, error) {
	input = strings.TrimSuffix(input, "\r")
	const (
		statePlain = iota
		stateSingle
		stateDouble
	)
	state := statePlain
	var args []string
	var cur strings.Builder
	started := false

	for i := 0; i < len(input); i++ {
		ch := input[i]
		switch state {
		case statePlain:
			switch ch {
			case ' ', '\t':
				if started {
					args = append(args, cur.String())
					cur.Reset()
					started = false
				}
			case '\'':
				state = stateSingle
				started = true
			case '"':
				state = stateDouble
				started = true
			case '\\':
				if i+1 >= len(input) {
					return nil, errors.New("trailing backslash is not valid")
				}
				i++
				cur.WriteByte(input[i])
				started = true
			default:
				cur.WriteByte(ch)
				started = true
			}
		case stateSingle:
			if ch == '\'' {
				state = statePlain
			} else {
				cur.WriteByte(ch)
			}
		case stateDouble:
			switch ch {
			case '"':
				state = statePlain
			case '\\':
				if i+1 >= len(input) {
					return nil, errors.New("trailing backslash is not valid")
				}
				i++
				cur.WriteByte(input[i])
			default:
				cur.WriteByte(ch)
			}
		}
	}
	if state != statePlain {
		return nil, errors.New("a quote was not closed")
	}
	if started {
		args = append(args, cur.String())
	}
	return args, nil
}
