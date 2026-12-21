package cli

import (
	"reflect"
	"testing"
)

func TestNormalizeArgsPowerShellAndPOSIX(t *testing.T) {
	in := []string{
		"init",
		"-Hostname", "oscar.local",
		"-Port", "443",
		"-TlsSan", "site.example.org",
		"-BackupMode", "single",
		"-BackupDir", `C:\OSCAR Backups`,
		"-DryRun:$true",
		"-h",
		"--already-posix=1",
		"--",
		"-UntouchedArg",
	}
	got := NormalizeArgs(in)
	want := []string{
		"init",
		"--hostname", "oscar.local",
		"--port", "443",
		"--tls-san", "site.example.org",
		"--backup-mode", "single",
		"--backup-dir", `C:\OSCAR Backups`,
		"--dry-run=true",
		"-h",
		"--already-posix=1",
		"--",
		"-UntouchedArg",
	}
	if !reflect.DeepEqual(got, want) {
		t.Fatalf("NormalizeArgs mismatch:\ngot:  %#v\nwant: %#v", got, want)
	}

	// Refresh-TLS PowerShell -PascalCase parity flags
	tlsIn := []string{
		"refresh-tls",
		"-Hostname", "oscar.site.local",
		"-TlsMode", "import",
		"-CertificatePath", `C:\certs\fullchain.pem`,
		"-PrivateKeyPath", `C:\certs\privkey.pem`,
		"-TlsSan", "10.0.0.5",
		"-NoAutoNetworkSans",
		"-AddHostsEntry",
		"-SkipHostsEntry",
		"-RotateKey",
	}
	tlsGot := NormalizeArgs(tlsIn)
	tlsWant := []string{
		"refresh-tls",
		"--hostname", "oscar.site.local",
		"--tls-mode", "import",
		"--certificate", `C:\certs\fullchain.pem`,
		"--private-key", `C:\certs\privkey.pem`,
		"--tls-san", "10.0.0.5",
		"--no-auto-network-sans",
		"--add-hosts-entry",
		"--skip-hosts-entry",
		"--rotate-key",
	}
	if !reflect.DeepEqual(tlsGot, tlsWant) {
		t.Fatalf("NormalizeArgs refresh-tls mismatch:\ngot:  %#v\nwant: %#v", tlsGot, tlsWant)
	}
}

func TestParseMenuLine(t *testing.T) {
	args, err := ParseMenuLine(`archive hold create --reason "legal hold 2026" --path '/srv/my dir' --escaped a\ b`)
	if err != nil {
		t.Fatalf("ParseMenuLine failed: %v", err)
	}
	want := []string{"archive", "hold", "create", "--reason", "legal hold 2026", "--path", "/srv/my dir", "--escaped", "a b"}
	if !reflect.DeepEqual(args, want) {
		t.Fatalf("got %#v, want %#v", args, want)
	}
	if _, err := ParseMenuLine(`init --hostname "unclosed`); err == nil {
		t.Fatal("expected error for unclosed quote")
	}
}
