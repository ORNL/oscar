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
	"github.com/ORNL/oscar/oscar-ctl/pkg/crypto"
	"github.com/ORNL/oscar/oscar-ctl/pkg/i18n"
	oscartls "github.com/ORNL/oscar/oscar-ctl/pkg/tls"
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

	cmd := strings.ToLower(strings.TrimSpace(args[0]))
	subArgs := args[1:]

	var err error
	switch cmd {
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
		err = cmdInternalExec(subArgs)
	default:
		fmt.Fprintf(stderr, "ERROR: unknown command %q (run `oscar-ctl help`)\n", cmd)
		return 2
	}

	if err != nil {
		fmt.Fprintf(stderr, "ERROR: %v\n", err)
		return 1
	}
	return 0
}

func printUsage(w io.Writer) {
	fmt.Fprintf(w, `oscar-ctl %s (%s/%s) — Unified OSCAR Host & Imager Engine

Usage:
  oscar-ctl version [--json]
  oscar-ctl verify-bundle [--dir PATH] [--no-receipt] [--json]
  oscar-ctl verify-signature --file PATH --sig PATH --pubkey PATH [--json]
  oscar-ctl tls-ensure --dir PATH [--hostname NAME] [--san VALUE]... [--rotate-key] [--json]
  oscar-ctl tls-inspect --dir PATH [--json]
  oscar-ctl locales [--json]
  oscar-ctl image [--list-drives | --render-user-data-only PATH | --iso FILE (--device DEV | --output-image IMG) --confirm ERASE-USB]
`, version.Version, runtime.GOOS, runtime.GOARCH)
}

func cmdVersion(args []string, stdout io.Writer) error {
	fs := flag.NewFlagSet("version", flag.ContinueOnError)
	fs.SetOutput(io.Discard)
	asJSON := fs.Bool("json", false, "output JSON")
	if err := fs.Parse(args); err != nil {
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
	dir := fs.String("dir", ".", "bundle root directory")
	noReceipt := fs.Bool("no-receipt", false, "skip writing .bundle-verified receipt")
	asJSON := fs.Bool("json", false, "output JSON")
	if err := fs.Parse(args); err != nil {
		return err
	}
	res, err := bundle.VerifyBundleDirectory(*dir, bundle.VerifyOptions{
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
