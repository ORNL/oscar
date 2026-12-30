package main

import (
	"context"
	"errors"
	"flag"
	"fmt"
	"io"
	"os"
	"strings"

	"github.com/ORNL/oscar/oscar-ctl/pkg/crypto"
	"github.com/ORNL/oscar/oscar-ctl/pkg/imager"
)

func printImageUsage(w io.Writer) {
	fmt.Fprintln(w, `OSCAR Bare-Metal Ubuntu Autoinstall USB Imager (oscar-ctl image)

Tip: For guided point-and-click USB creation or local host installation,
     use the native OSCAR Installer & Imager desktop app.

Common CLI workflows:
  List candidate removable USB drives (OS/OSCAR/backup disks are protected):
    oscar-ctl image --list-drives

  Create a UEFI Secure Boot Ubuntu + OSCAR Autoinstall USB drive:
    oscar-ctl image --iso /path/to/ubuntu-26.04-live-server-amd64.iso \
      --offline-bundle /path/to/oscar-*-offline-full.zip \
      --device /dev/sdX --confirm ERASE-USB

  Build a raw GPT disk image file instead of writing a physical USB:
    oscar-ctl image --iso /path/to/ubuntu.iso --output-image oscar-usb.img --confirm ERASE-USB

  Render autoinstall user-data YAML or Technician Handover One-Sheet PDF only:
    oscar-ctl image --hostname portal-01 --render-user-data-only ./user-data.yaml
    oscar-ctl image --hostname portal-01 --render-one-sheet-pdf-only ./onesheet.pdf

Options:
  --profile server|desktop          Install profile (default: server)
  --hostname NAME                   Target hostname (default: oscar-host)
  --username NAME                   Linux admin username (default: oscaradmin)
  --target-lang CODE / --lang CODE  Starting language code (default: en)
  --keyboard LAYOUT                 Keyboard layout (default: us)
  --timezone TZ                     IANA timezone (default: UTC)
  --one-sheet-pdf PATH              Local 0600 One-Sheet PDF path (default: ~/Desktop/OSCAR-Install-OneSheet-*.pdf)
  --no-one-sheet-pdf                Skip generating the local Technician One-Sheet PDF
  --unattended                      Skip the 2-step GRUB Safe-Default confirmation menu (CI / blank-server rack imaging only)
  --json                            Emit machine-readable JSON output`)
}

func cmdImage(args []string, stdout, stderr io.Writer) error {
	if len(args) == 0 {
		printImageUsage(stdout)
		return nil
	}
	switch strings.ToLower(strings.TrimSpace(args[0])) {
	case "-h", "--help", "help":
		printImageUsage(stdout)
		return nil
	}

	fs := flag.NewFlagSet("image", flag.ContinueOnError)
	fs.SetOutput(io.Discard)

	listDrives := fs.Bool("list-drives", false, "list candidate removable USB drives")
	renderOnly := fs.String("render-user-data-only", "", "render autoinstall user-data YAML to PATH and exit")
	renderPDFOnly := fs.String("render-one-sheet-pdf-only", "", "render 2-page Technician Handover One-Sheet PDF to PATH and exit")
	asJSON := fs.Bool("json", false, "output JSON")

	profile := fs.String("profile", imager.ProfileServer, "install profile: server|desktop")
	isoPath := fs.String("iso", "", "path to Ubuntu LTS ISO")
	offlineBundle := fs.String("offline-bundle", "", "path to OSCAR offline bundle zip")
	device := fs.String("device", "", "target removable USB device (e.g. /dev/sdX, /dev/disk4, or Windows disk number)")
	outputImage := fs.String("output-image", "", "write GPT disk image to file instead of physical USB")
	imageSizeGiB := fs.Int("image-size-gib", 0, "disk image size in GiB for --output-image")
	confirmToken := fs.String("confirm", "", "destructive confirmation token (must be ERASE-USB)")
	templateDir := fs.String("template-dir", "", "optional override directory for CIDATA autoinstall templates")

	hostname := fs.String("hostname", "oscar-host", "target hostname")
	username := fs.String("username", "oscaradmin", "target Linux admin username")
	pwFile := fs.String("password-file", "", "0600 file containing Linux admin password")
	pwHash := fs.String("password-hash", "", "pre-hashed SHA-512 ($6$) Linux admin password")
	opUser := fs.String("operator-user", "oscarop", "desktop local operator username")
	opPWFile := fs.String("operator-password-file", "", "0600 file containing desktop operator password")
	opPWHash := fs.String("operator-password-hash", "", "pre-hashed SHA-512 ($6$) operator password")
	luksFile := fs.String("luks-passphrase-file", "", "0600 file containing LUKS2 passphrase")
	reqSudoPW := fs.Bool("require-sudo-password", false, "require password for sudo on target")
	sshKeysOnly := fs.Bool("ssh-keys-only", false, "disable SSH password authentication")
	var sshKeyFiles multiStringFlag
	fs.Var(&sshKeyFiles, "ssh-key-file", "SSH public key file (repeatable)")

	oscarPWFile := fs.String("oscar-admin-password-file", "", "0600 file containing initial OSCAR web admin password")
	oscarPWHash := fs.String("oscar-admin-password-hash", "", "pre-encoded PBKDF2 OSCAR web admin hash")
	lanesFile := fs.String("lanes-file", "", "pre-staged lanes.csv or config.json")
	autoInit := fs.Bool("auto-init-oscar", false, "automatically initialize OSCAR on first boot")
	seedDir := fs.String("seed-dir", "", "optional directory of extra seed files")
	var seedFiles multiStringFlag
	fs.Var(&seedFiles, "seed-file", "optional extra seed file (repeatable)")

	staticIP := fs.String("static-ip", "", "optional static IPv4/CIDR")
	gateway := fs.String("gateway", "", "optional static IPv4 gateway")
	dns := fs.String("dns", "", "optional static DNS server(s)")
	ntp := fs.String("ntp", "", "optional local NTP server(s)")
	wifiSSID := fs.String("wifi-ssid", "", "optional Wi-Fi SSID")
	wifiPWFile := fs.String("wifi-password-file", "", "0600 file containing Wi-Fi passphrase")
	wifiSec := fs.String("wifi-security", "wpa2-psk", "Wi-Fi security: wpa2-psk|wpa3-sae|open")
	wifiCountry := fs.String("wifi-country", "US", "2-letter Wi-Fi regulatory country code")
	wifiHidden := fs.Bool("wifi-hidden", false, "Wi-Fi network is hidden")

	targetLang := fs.String("target-lang", "en", "target starting language code")
	fs.StringVar(targetLang, "lang", "en", "alias for --target-lang")
	keyboard := fs.String("keyboard", "us", "target keyboard layout")
	timezone := fs.String("timezone", "UTC", "target IANA timezone")

	oneSheetPDF := fs.String("one-sheet-pdf", "", "output path for local 0600 Technician Handover One-Sheet PDF")
	noOneSheetPDF := fs.Bool("no-one-sheet-pdf", false, "skip generating local One-Sheet PDF")
	handoverHTML := fs.String("handover-html", "", "output path for local 0600 11-language Handover Guide HTML")
	noHandoverHTML := fs.Bool("no-handover-html", false, "skip generating 11-language Handover Guide HTML")
	eject := fs.Bool("eject", true, "eject physical USB drive after flush")
	unattended := fs.Bool("unattended", false, "skip the 2-step GRUB Safe-Default confirmation menu (CI / blank-server factory imaging only)")

	if err := fs.Parse(args); err != nil {
		if errors.Is(err, flag.ErrHelp) {
			printImageUsage(stdout)
			return nil
		}
		return err
	}

	ctx := context.Background()

	if *listDrives {
		drives, err := imager.ListSafeUSBDrives(ctx)
		if err != nil {
			return err
		}
		if *asJSON {
			return writeJSON(stdout, map[string]any{"drives": drives})
		}
		fmt.Fprintln(stdout, "Candidate removable USB drives (Protected OS / OSCAR / backup disks are automatically excluded):")
		if len(drives) == 0 {
			fmt.Fprintln(stdout, "  (none detected)")
			return nil
		}
		for _, d := range drives {
			fmt.Fprintf(stdout, "  %s\t%s\t%s\t%s\n", d.ID, d.SizeHuman, d.Label, d.Bus)
		}
		return nil
	}

	spec := imager.USBSpec{
		Profile:                *profile,
		ISOPath:                *isoPath,
		OfflineBundlePath:      *offlineBundle,
		DeviceID:               *device,
		OutputImage:            *outputImage,
		ImageSizeGiB:           *imageSizeGiB,
		ConfirmToken:           *confirmToken,
		TemplateDir:            *templateDir,
		Hostname:               *hostname,
		Username:               *username,
		PasswordHash:           *pwHash,
		OperatorUser:           *opUser,
		OperatorPasswordHash:   *opPWHash,
		RequireSudoPassword:    *reqSudoPW,
		SSHKeysOnly:            *sshKeysOnly,
		OscarAdminPasswordHash: *oscarPWHash,
		AutoInitOscar:          *autoInit,
		LanesFile:              *lanesFile,
		SeedDir:                *seedDir,
		SeedFiles:              seedFiles,
		StaticIP:               *staticIP,
		Gateway:                *gateway,
		DNS:                    *dns,
		NTP:                    *ntp,
		WiFiSSID:               *wifiSSID,
		WiFiSecurity:           *wifiSec,
		WiFiCountry:            *wifiCountry,
		WiFiHidden:             *wifiHidden,
		TargetLanguage:         *targetLang,
		KeyboardLayout:         *keyboard,
		Timezone:               *timezone,
		OneSheetPDFPath:        *oneSheetPDF,
		NoOneSheetPDF:          *noOneSheetPDF,
		HandoverHTMLPath:       *handoverHTML,
		NoHandoverHTML:         *noHandoverHTML,
		EjectAfterWrite:        *eject,
		UnattendedBoot:         *unattended,
	}

	if *pwFile != "" {
		pw, err := crypto.ReadSingleLinePasswordFile(*pwFile, "Linux admin password", 12)
		if err != nil {
			return err
		}
		spec.PasswordPlain = pw
	}
	if *opPWFile != "" {
		pw, err := crypto.ReadSingleLinePasswordFile(*opPWFile, "Local operator desktop password", 10)
		if err != nil {
			return err
		}
		spec.OperatorPassword = pw
	}
	if *luksFile != "" {
		pw, err := crypto.ReadSingleLinePasswordFile(*luksFile, "LUKS2 passphrase", 12)
		if err != nil {
			return err
		}
		spec.LUKSPassphrase = pw
	}
	if *oscarPWFile != "" {
		pw, err := crypto.ReadSingleLinePasswordFile(*oscarPWFile, "OSCAR web admin password", 14)
		if err != nil {
			return err
		}
		spec.OscarAdminPassword = pw
	}
	if *wifiPWFile != "" {
		pw, err := crypto.ReadSingleLinePasswordFile(*wifiPWFile, "Wi-Fi passphrase", 8)
		if err != nil {
			return err
		}
		spec.WiFiPassword = pw
	}
	for _, kf := range sshKeyFiles {
		raw, err := os.ReadFile(kf)
		if err != nil {
			return fmt.Errorf("read SSH key file %s: %w", kf, err)
		}
		for _, ln := range strings.Split(string(raw), "\n") {
			ln = strings.TrimSpace(strings.TrimSuffix(ln, "\r"))
			if ln != "" && !strings.HasPrefix(ln, "#") {
				spec.SSHKeys = append(spec.SSHKeys, ln)
			}
		}
	}

	if *renderOnly != "" {
		if spec.PasswordHash == "" {
			plain := spec.PasswordPlain
			if plain == "" {
				gen, err := crypto.GenerateRandomPassphrase(4, 4)
				if err != nil {
					return err
				}
				plain = gen
			}
			h, err := crypto.HashLinuxSHA512Crypt(plain)
			if err != nil {
				return err
			}
			spec.PasswordHash = h
		}
		if spec.Profile == imager.ProfileDesktop && spec.OperatorPasswordHash == "" {
			plain := spec.OperatorPassword
			if plain == "" {
				gen, err := crypto.GenerateRandomPassphrase(4, 4)
				if err != nil {
					return err
				}
				plain = gen
			}
			h, err := crypto.HashLinuxSHA512Crypt(plain)
			if err != nil {
				return err
			}
			spec.OperatorPasswordHash = h
		}
		tpl, err := imager.ReadEmbeddedTemplate("user-data.yaml")
		if err != nil {
			return err
		}
		rendered, err := imager.RenderUserData(string(tpl), spec)
		if err != nil {
			return err
		}
		if err := os.WriteFile(*renderOnly, []byte(rendered), 0o600); err != nil {
			return err
		}
		if *asJSON {
			return writeJSON(stdout, map[string]string{"renderedPath": *renderOnly})
		}
		fmt.Fprintf(stdout, "Rendered autoinstall user-data to %s\n", *renderOnly)
		return nil
	}

	if *renderPDFOnly != "" {
		pdfData := imager.OneSheetData{
			Hostname:                   spec.Hostname,
			Username:                   spec.Username,
			InstallProfile:             spec.Profile,
			OperatorUser:               spec.OperatorUser,
			OperatorPasswordPlain:      spec.OperatorPassword,
			OperatorPasswordHashedOnly: spec.OperatorPassword == "" && spec.OperatorPasswordHash != "",
			LinuxPasswordPlain:         spec.PasswordPlain,
			LinuxPasswordHashedOnly:    spec.PasswordPlain == "" && spec.PasswordHash != "",
			RequireSudoPassword:        spec.RequireSudoPassword,
			LUKSPassphrase:             spec.LUKSPassphrase,
			SSHKeysOnly:                spec.SSHKeysOnly,
			SSHKeys:                    spec.SSHKeys,
			OscarWebPasswordPlain:      spec.OscarAdminPassword,
			OscarWebPasswordHashedOnly: spec.OscarAdminPassword == "" && spec.OscarAdminPasswordHash != "",
			AutoInitOscar:              spec.AutoInitOscar,
			ISOPath:                    spec.ISOPath,
			BundlePath:                 spec.OfflineBundlePath,
			LanesFile:                  spec.LanesFile,
			SeedDir:                    spec.SeedDir,
			SeedFiles:                  spec.SeedFiles,
		}
		if err := imager.WriteTechnicianOneSheetPDF(*renderPDFOnly, pdfData); err != nil {
			return err
		}
		if *asJSON {
			return writeJSON(stdout, map[string]string{"pdfPath": *renderPDFOnly})
		}
		fmt.Fprintf(stdout, "Rendered Technician Handover One-Sheet PDF to %s\n", *renderPDFOnly)
		return nil
	}

	if spec.ISOPath == "" {
		return errors.New("--iso is required (or pass --list-drives / --render-user-data-only / --render-one-sheet-pdf-only)")
	}

	sink := func(ev imager.ProgressEvent) {
		if !*asJSON && ev.LogLine != "" {
			fmt.Fprintf(stderr, "==> [%3d%%] %s\n", ev.Percent, ev.LogLine)
		}
	}
	res, err := imager.BuildAutoinstallUSB(ctx, spec, sink)
	if err != nil {
		return err
	}
	if *asJSON {
		return writeJSON(stdout, res)
	}
	fmt.Fprintf(stdout, "SUCCESS: OSCAR Bare-Metal Autoinstall USB ready on %s.\n", res.Target)
	if res.OneSheetPDFPath != "" {
		fmt.Fprintf(stdout, "TECHNICIAN ONE-SHEET PDF (local 0600, NEVER on USB): %s\n", res.OneSheetPDFPath)
	}
	return nil
}
