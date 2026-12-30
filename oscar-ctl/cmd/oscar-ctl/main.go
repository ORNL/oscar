package main

import (
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io"
	"os"
	"runtime"
	"strings"
	"time"

	"github.com/ORNL/oscar/oscar-ctl/pkg/bundle"
	"github.com/ORNL/oscar/oscar-ctl/pkg/cli"
	"github.com/ORNL/oscar/oscar-ctl/pkg/crypto"
	"github.com/ORNL/oscar/oscar-ctl/pkg/i18n"
	oscartls "github.com/ORNL/oscar/oscar-ctl/pkg/tls"
	"github.com/ORNL/oscar/oscar-ctl/pkg/update"
	"github.com/ORNL/oscar/oscar-ctl/pkg/version"
)

func main() {
	os.Exit(run(os.Args[1:], os.Stdout, os.Stderr))
}

func run(args []string, stdout, stderr io.Writer) int {
	if len(args) == 0 {
		printUsage(stdout)
		return 0
	}

	// Normalize Windows PowerShell -PascalCase flags into canonical POSIX --kebab-case.
	norm := cli.NormalizeArgs(args)
	cmd := strings.ToLower(strings.TrimSpace(norm[0]))
	subArgs := norm[1:]

	var err error
	switch cmd {
	case "--menu", "menu":
		return runInteractiveMenu(os.Stdin, stdout, stderr)
	case "help", "-h", "--help":
		printUsage(stdout)
		return 0
	case "version", "--version":
		err = cmdVersion(subArgs, stdout)
	case "verify-bundle":
		err = cmdVerifyBundle(subArgs, stdout)
	case "verify-signature":
		err = cmdVerifySignature(subArgs, stdout)
	case "tls-ensure":
		err = cmdTLSEnsure(subArgs, stdout)
	case "tls-inspect":
		err = cmdTLSInspect(subArgs, stdout)
	case "locales":
		err = cmdLocales(subArgs, stdout)
	case "image", "create-autoinstall-usb":
		err = cmdImage(subArgs, stdout, stderr)
	case "internal-exec":
		err = cmdInternalExec(subArgs, stdout)
	case "refresh-tls":
		err = cmdRefreshTLS(subArgs, stdout, stderr)
	case "check":
		err = cmdCheck(subArgs, stdout)
	case "status":
		err = cmdStatus(subArgs, stdout)
	case "stop":
		err = cmdStop(subArgs, stdout)
	case "support-bundle":
		err = cmdSupportBundle(subArgs, stdout, stderr)
	case "logs":
		err = cmdLogs(subArgs, stdout, stderr)
	case "site-reference":
		err = cmdSiteReference(subArgs, stdout)
	case "reset-admin-password":
		err = cmdResetAdminPassword(subArgs, stdout, stderr)
	case "host-health":
		err = cmdHostHealth(subArgs, stdout, stderr)
	case "ups":
		err = cmdUPS(subArgs, stdout, stderr)
	case "remote-access":
		err = cmdRemoteAccess(subArgs, stdout, stderr)
	case "host-admin":
		err = cmdHostAdmin(subArgs, stdout, stderr)
	case "update", "self-update":
		err = cmdUpdate(subArgs, stdout, stderr)
	case "init", "upgrade", "host-check", "verify", "start", "restart",
		"backup", "backup-verify", "restore", "archive",
		"usb-backup", "continual-backup",
		"sandbox", "training-sandbox", "academy", "rpm-proxy",
		"os-patch", "identify-nics", "macos":
		err = fmt.Errorf("use './oscar.sh %s' (Linux/macOS) or '.\\oscar.bat %s' (Windows) to run %s", cmd, cmd, cmd)
	default:
		if strings.HasPrefix(args[0], "-") {
			fmt.Fprintf(stderr, "ERROR: unknown flag %q. Run 'oscar-ctl --help' for usage.\n", args[0])
		} else {
			fmt.Fprintf(stderr, "ERROR: unknown command %q. Run 'oscar-ctl --help' for usage.\n", cmd)
		}
		return 2
	}

	if err != nil {
		fmt.Fprintf(stderr, "ERROR: %v\n", err)
		var ece *update.ExitCodeError
		if errors.As(err, &ece) && ece.Code > 0 {
			return ece.Code
		}
		return 1
	}
	return 0
}

func printUsage(w io.Writer) {
	fmt.Fprintf(w, `oscar-ctl %s (%s/%s) — OSCAR Imager & Certified Host Engine

Usage:
  oscar-ctl [--menu]
  oscar-ctl image [--list-drives | --render-user-data-only PATH | --iso FILE (--device DEV | --output-image IMG) --confirm ERASE-USB]
  oscar-ctl refresh-tls [--hostname HOST] [--tls-san SAN] [--tls-mode self-signed|import] [--rotate-key]
  oscar-ctl check | status | stop | logs | support-bundle | site-reference | reset-admin-password
  oscar-ctl host-health <snapshot|status> [--dir DIR] [--json] [--quiet]
  oscar-ctl ups <status|simulate|poll|configure|shutdown|agent-watch> [--dir DIR] [--json]
  oscar-ctl remote-access <enable|status|logs|rotate-key|disable|sync|stop-if-enabled> [--dir DIR]
  oscar-ctl host-admin <status|process-once|heartbeat|agent-watch> [--dir DIR] [--json]
  oscar-ctl update <check|apply|channel|status|poll-bridge|prune-after-upgrade> [--dir DIR]
  oscar-ctl tls-ensure | tls-inspect
  oscar-ctl verify-bundle | verify-signature
  oscar-ctl locales | version | help

Other host lifecycle, storage, backup, and extension commands (init, upgrade,
start, restart, backup, archive, usb-backup, sandbox, academy,
and update/host-admin/ups/host-health agent installation) are invoked via
oscar.sh (Linux/macOS) or oscar.bat (Windows).
`, version.Version, runtime.GOOS, runtime.GOARCH)
}

func cmdVersion(args []string, stdout io.Writer) error {
	fs := flag.NewFlagSet("version", flag.ContinueOnError)
	fs.SetOutput(io.Discard)
	asJSON := fs.Bool("json", false, "output JSON")
	if err := fs.Parse(args); err != nil {
		if errors.Is(err, flag.ErrHelp) {
			fmt.Fprintln(stdout, "Usage: oscar-ctl version [--json]")
			return nil
		}
		return err
	}
	info := map[string]string{
		"version":   version.Version,
		"commit":    version.Commit,
		"buildDate": version.BuildDate,
		"goVersion": runtime.Version(),
		"os":        runtime.GOOS,
		"arch":      runtime.GOARCH,
	}
	if *asJSON {
		return writeJSON(stdout, info)
	}
	fmt.Fprintf(stdout, "oscar-ctl %s (%s/%s, %s)\n", info["version"], info["os"], info["arch"], info["goVersion"])
	return nil
}

func cmdVerifyBundle(args []string, stdout io.Writer) error {
	fs := flag.NewFlagSet("verify-bundle", flag.ContinueOnError)
	fs.SetOutput(io.Discard)
	dir := fs.String("dir", "", "bundle root directory")
	noReceipt := fs.Bool("no-receipt", false, "skip writing .bundle-verified receipt")
	asJSON := fs.Bool("json", false, "output JSON")
	if err := fs.Parse(args); err != nil {
		if errors.Is(err, flag.ErrHelp) {
			fmt.Fprintln(stdout, "Usage: oscar-ctl verify-bundle [--dir DIR] [--no-receipt] [--json]")
			return nil
		}
		return err
	}
	res, err := bundle.VerifyBundleDirectory(resolveReleaseDir(*dir), bundle.VerifyOptions{
		WriteReceipt: !*noReceipt,
	})
	if err != nil {
		return err
	}
	if *asJSON {
		return writeJSON(stdout, res)
	}
	fmt.Fprintf(stdout, "Bundle integrity verified: %d files (manifest %s).\n", res.VerifiedFiles, res.ManifestHash)
	return nil
}

func cmdVerifySignature(args []string, stdout io.Writer) error {
	fs := flag.NewFlagSet("verify-signature", flag.ContinueOnError)
	fs.SetOutput(io.Discard)
	filePath := fs.String("file", "", "artifact file path")
	sigPath := fs.String("sig", "", "detached Ed25519 signature path")
	pubPath := fs.String("pubkey", "", "Ed25519 PEM public key bundle path")
	asJSON := fs.Bool("json", false, "output JSON")
	if err := fs.Parse(args); err != nil {
		if errors.Is(err, flag.ErrHelp) {
			fmt.Fprintln(stdout, "Usage: oscar-ctl verify-signature --file FILE --sig SIG --pubkey PUBKEY [--json]")
			return nil
		}
		return err
	}
	if *filePath == "" || *sigPath == "" || *pubPath == "" {
		return errors.New("--file, --sig, and --pubkey are required")
	}
	ok, err := crypto.VerifyEd25519File(*filePath, *sigPath, *pubPath)
	if err != nil {
		return err
	}
	if !ok {
		return errors.New("Ed25519 signature verification failed")
	}
	if *asJSON {
		return writeJSON(stdout, map[string]any{"verified": true, "file": *filePath})
	}
	fmt.Fprintf(stdout, "OK: Ed25519 signature verified for %s\n", *filePath)
	return nil
}

type multiStringFlag []string

func (m *multiStringFlag) String() string { return strings.Join(*m, ",") }
func (m *multiStringFlag) Set(v string) error {
	*m = append(*m, v)
	return nil
}

func cmdTLSEnsure(args []string, stdout io.Writer) error {
	fs := flag.NewFlagSet("tls-ensure", flag.ContinueOnError)
	fs.SetOutput(io.Discard)
	dir := fs.String("dir", "", "TLS directory path")
	hostname := fs.String("hostname", "oscar.local", "primary hostname")
	rotateKey := fs.Bool("rotate-key", false, "rotate server leaf keypair (breaks existing SPKI pins)")
	asJSON := fs.Bool("json", false, "output JSON")
	var sans multiStringFlag
	fs.Var(&sans, "san", "subject alternative name (repeatable)")
	if err := fs.Parse(args); err != nil {
		if errors.Is(err, flag.ErrHelp) {
			fmt.Fprintln(stdout, "Usage: oscar-ctl tls-ensure --dir DIR [--hostname oscar.local] [--san SAN]... [--rotate-key] [--json]")
			return nil
		}
		return err
	}
	if *dir == "" {
		return errors.New("--dir is required")
	}
	insp, err := oscartls.EnsureSelfSignedPKI(oscartls.GenerateOptions{
		TLSDir:     *dir,
		CommonName: *hostname,
		SANs:       sans,
		RotateKey:  *rotateKey,
		Now:        time.Now().UTC(),
	})
	if err != nil {
		return err
	}
	if *asJSON {
		return writeJSON(stdout, insp)
	}
	fmt.Fprintf(stdout, "TLS ready: trust=%s spkiSha256=%s notAfter=%s\n",
		insp.TrustCertFile, insp.SPKISHA256Base64, insp.NotAfter.Format(time.RFC3339))
	return nil
}

func cmdTLSInspect(args []string, stdout io.Writer) error {
	fs := flag.NewFlagSet("tls-inspect", flag.ContinueOnError)
	fs.SetOutput(io.Discard)
	dir := fs.String("dir", "", "TLS directory path")
	asJSON := fs.Bool("json", false, "output JSON")
	if err := fs.Parse(args); err != nil {
		if errors.Is(err, flag.ErrHelp) {
			fmt.Fprintln(stdout, "Usage: oscar-ctl tls-inspect --dir DIR [--json]")
			return nil
		}
		return err
	}
	if *dir == "" {
		return errors.New("--dir is required")
	}
	insp, err := oscartls.InspectTLS(*dir, time.Now().UTC())
	if err != nil {
		return err
	}
	if *asJSON {
		return writeJSON(stdout, insp)
	}
	fmt.Fprintf(stdout, "ORIGIN=%s\nTRUST_CERT=%s\nSPKI_SHA256=%s\nNOT_AFTER=%s\n",
		insp.Origin, insp.TrustCertFile, insp.SPKISHA256Base64, insp.NotAfter.Format(time.RFC3339))
	return nil
}

func cmdLocales(args []string, stdout io.Writer) error {
	fs := flag.NewFlagSet("locales", flag.ContinueOnError)
	fs.SetOutput(io.Discard)
	asJSON := fs.Bool("json", false, "output JSON")
	if err := fs.Parse(args); err != nil {
		if errors.Is(err, flag.ErrHelp) {
			fmt.Fprintln(stdout, "Usage: oscar-ctl locales [--json]")
			return nil
		}
		return err
	}
	cat, err := i18n.LoadEmbedded()
	if err != nil {
		return err
	}
	if *asJSON {
		return writeJSON(stdout, cat.Languages())
	}
	for _, l := range cat.Languages() {
		fmt.Fprintf(stdout, "%s\t%s\t%s\t%s\n", l.Code, l.Dir, l.EnglishName, l.NativeName)
	}
	return nil
}

func writeJSON(w io.Writer, v any) error {
	enc := json.NewEncoder(w)
	enc.SetIndent("", "  ")
	return enc.Encode(v)
}
