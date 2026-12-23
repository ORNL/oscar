package imager

import (
	"context"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"os"
	"os/user"
	"path/filepath"
	"runtime"
	"strconv"
	"strings"
	"time"

	"github.com/ORNL/oscar/oscar-ctl/pkg/crypto"
	"github.com/ORNL/oscar/oscar-ctl/pkg/i18n"
)

const fat32MaxFileBytes int64 = (4 * 1024 * 1024 * 1024) - 1

// usbSession represents a prepared 3-partition GPT mount context created by platform writers.
type usbSession struct {
	TargetDesc string
	ISOMount   string
	LiveMount  string
	CidataMnt  string
	MediaMount string
	UnmountISO func() error
	Close      func(eject bool) error
}

// BuildAutoinstallUSB builds a 3-partition UEFI Secure Boot Ubuntu + OSCAR autoinstall USB
// or raw disk image (--output-image) and generates local-only 0600 Technician Handover files.
func BuildAutoinstallUSB(ctx context.Context, spec USBSpec, sink ProgressSink) (*BuildResult, error) {
	if spec.Profile == "" {
		spec.Profile = ProfileServer
	}
	if spec.Profile != ProfileServer && spec.Profile != ProfileDesktop {
		return nil, fmt.Errorf("unsupported install profile %q (expected server or desktop)", spec.Profile)
	}
	if spec.ConfirmToken != ConfirmEraseUSB {
		return nil, fmt.Errorf("missing explicit destructive confirmation token (expected %q)", ConfirmEraseUSB)
	}
	if strings.TrimSpace(spec.ISOPath) == "" {
		return nil, errors.New("Ubuntu ISO path is required")
	}
	if fi, err := os.Stat(spec.ISOPath); err != nil || !fi.Mode().IsRegular() {
		return nil, fmt.Errorf("Ubuntu ISO file not found: %s", spec.ISOPath)
	}
	if spec.OfflineBundlePath != "" {
		if fi, err := os.Stat(spec.OfflineBundlePath); err != nil || !fi.Mode().IsRegular() {
			return nil, fmt.Errorf("OSCAR offline bundle not found: %s", spec.OfflineBundlePath)
		}
	}
	if (spec.DeviceID == "" && spec.OutputImage == "") || (spec.DeviceID != "" && spec.OutputImage != "") {
		return nil, errors.New("specify exactly one of DeviceID or OutputImage")
	}

	if spec.Hostname == "" {
		spec.Hostname = "oscar-host"
	}
	if spec.Username == "" {
		spec.Username = "oscaradmin"
	}
	if spec.OperatorUser == "" {
		spec.OperatorUser = "oscarop"
	}
	if spec.TargetLanguage == "" {
		spec.TargetLanguage = "en"
	}
	if spec.KeyboardLayout == "" {
		spec.KeyboardLayout = "us"
	}
	if spec.Timezone == "" {
		spec.Timezone = "UTC"
	}

	// Resolve passwords & hashes securely
	res := &BuildResult{
		Profile:  spec.Profile,
		Hostname: spec.Hostname,
	}

	linuxPWPlain := spec.PasswordPlain
	if spec.PasswordHash == "" {
		if linuxPWPlain == "" {
			gen, err := crypto.GenerateRandomPassphrase(4, 4)
			if err != nil {
				return nil, err
			}
			linuxPWPlain = gen
			res.GeneratedLinuxPW = true
		} else if err := crypto.ValidatePassword(linuxPWPlain, "Linux admin password", 12); err != nil {
			return nil, err
		}
		h, err := crypto.HashLinuxSHA512Crypt(linuxPWPlain)
		if err != nil {
			return nil, err
		}
		spec.PasswordHash = h
	}

	opPWPlain := spec.OperatorPassword
	if spec.Profile == ProfileDesktop && spec.OperatorPasswordHash == "" {
		if opPWPlain == "" {
			gen, err := crypto.GenerateRandomPassphrase(1, 20)
			if err != nil {
				return nil, err
			}
			opPWPlain = gen
			res.GeneratedOperatorPW = true
		} else if err := crypto.ValidatePassword(opPWPlain, "Local operator desktop password", 10); err != nil {
			return nil, err
		}
		h, err := crypto.HashLinuxSHA512Crypt(opPWPlain)
		if err != nil {
			return nil, err
		}
		spec.OperatorPasswordHash = h
	}

	oscarPWPlain := spec.OscarAdminPassword
	if spec.OscarAdminPasswordHash == "" && oscarPWPlain != "" {
		if err := crypto.ValidatePassword(oscarPWPlain, "OSCAR web admin password", 14); err != nil {
			return nil, err
		}
		enc, err := crypto.EncodeOscarAdminPBKDF2(oscarPWPlain)
		if err != nil {
			return nil, err
		}
		spec.OscarAdminPasswordHash = enc
	}
	if spec.AutoInitOscar {
		if spec.OfflineBundlePath == "" {
			return nil, errors.New("--auto-init-oscar requires an OSCAR offline bundle")
		}
		if spec.OscarAdminPasswordHash == "" {
			return nil, errors.New("--auto-init-oscar requires an initial OSCAR web admin password or hash")
		}
	}
	if spec.LUKSPassphrase != "" {
		if err := crypto.ValidatePassword(spec.LUKSPassphrase, "LUKS2 passphrase", 12); err != nil {
			return nil, err
		}
	}

	// When no explicit --template-dir override was supplied, prefer verified autoinstall
	// templates & locale catalogs from INSIDE the selected OSCAR offline bundle ZIP so
	// older installed OSCAR Imager binaries automatically adopt newer release templates!
	if spec.TemplateDir == "" && spec.OfflineBundlePath != "" {
		if bundleTplDir, terr := extractTemplatesFromOfflineBundle(spec.OfflineBundlePath); terr == nil && bundleTplDir != "" {
			spec.TemplateDir = bundleTplDir
			defer os.RemoveAll(bundleTplDir)
		}
	}

	// Render cloud-init user-data before touching any target media.
	tplUserData, err := loadTemplateFile(spec.TemplateDir, "user-data.yaml")
	if err != nil {
		return nil, err
	}
	renderedUserData, err := RenderUserData(string(tplUserData), spec)
	if err != nil {
		return nil, fmt.Errorf("render user-data.yaml: %w", err)
	}

	// Prepare optional generated seed files (site-network.env, wifi.env) in a private 0700 dir.
	seedTmpDir, err := os.MkdirTemp("", "oscar-imager-seeds-*")
	if err != nil {
		return nil, err
	}
	_ = os.Chmod(seedTmpDir, 0o700)
	defer func() { _ = crypto.ScrubAndRemoveDir(seedTmpDir) }()

	extraSeeds := append([]string(nil), spec.SeedFiles...)
	staticNetSummary := ""
	if strings.TrimSpace(spec.StaticIP) != "" {
		netContent := BuildSiteNetworkEnv(spec.Hostname, spec.StaticIP, spec.Gateway, spec.DNS, spec.NTP)
		netPath := filepath.Join(seedTmpDir, "site-network.env")
		if err := writeFileAtomic(netPath, []byte(netContent), 0o600); err != nil {
			return nil, err
		}
		extraSeeds = append(extraSeeds, netPath)
		staticNetSummary = strings.TrimSpace(spec.StaticIP)
		if spec.Gateway != "" {
			staticNetSummary += " (GW " + strings.TrimSpace(spec.Gateway) + ")"
		}
	}
	if strings.TrimSpace(spec.WiFiSSID) != "" {
		wifiContent, err := BuildWiFiSeedEnv(spec.WiFiSSID, spec.WiFiPassword, spec.WiFiSecurity, spec.WiFiCountry, spec.WiFiHidden)
		if err != nil {
			return nil, err
		}
		wifiPath := filepath.Join(seedTmpDir, "wifi.env")
		if err := writeFileAtomic(wifiPath, []byte(wifiContent), 0o600); err != nil {
			return nil, err
		}
		extraSeeds = append(extraSeeds, wifiPath)
	}

	emit(sink, ProgressEvent{
		PhaseIndex: 1, Phase: "prepare", Percent: 10,
		Message: "Validating ISO and preparing 3-partition UEFI Secure Boot GPT target...",
		LogLine: fmt.Sprintf("Preparing %s UEFI Secure Boot GPT layout", spec.Profile),
	})

	sess, err := openUSBSession(ctx, spec, sink)
	if err != nil {
		return nil, err
	}
	res.Target = sess.TargetDesc
	closed := false
	defer func() {
		if !closed {
			_ = sess.Close(false)
		}
	}()

	// Step 1: Validate mounted Ubuntu ISO matches requested profile & UEFI Secure Boot.
	if err := validateMountedUbuntuISO(sess.ISOMount, spec.Profile); err != nil {
		return nil, err
	}

	// Step 2: Copy signed Ubuntu ISO files into UBUNTU_LIVE FAT32 and patch grub.cfg.
	emit(sink, ProgressEvent{
		PhaseIndex: 1, Phase: "copy-iso", Percent: 35,
		Message: "Copying signed Ubuntu ISO files to UBUNTU_LIVE (FAT32)...",
		LogLine: "Copying signed Ubuntu ISO files to UBUNTU_LIVE...",
	})
	if err := copyISOTreeToFAT32(ctx, sess.ISOMount, sess.LiveMount, sink); err != nil {
		return nil, fmt.Errorf("copy ISO tree to UBUNTU_LIVE: %w", err)
	}
	grubCfg := filepath.Join(sess.LiveMount, "boot", "grub", "grub.cfg")
	if err := PatchGrubCfg(grubCfg, spec.UnattendedBoot); err != nil {
		return nil, fmt.Errorf("patch grub.cfg: %w", err)
	}
	if sess.UnmountISO != nil {
		_ = sess.UnmountISO()
	}

	// Step 3: Stage CIDATA partition (user-data, meta-data, standalone helpers, 11 locales).
	emit(sink, ProgressEvent{
		PhaseIndex: 1, Phase: "stage-cidata", Percent: 62,
		Message: "Staging declarative cloud-init autoinstall profile & helpers to CIDATA...",
		LogLine: "Staging CIDATA autoinstall profile and standalone helpers...",
	})
	if err := stageCIDATAPartition(sess.CidataMnt, renderedUserData, spec); err != nil {
		return nil, fmt.Errorf("stage CIDATA: %w", err)
	}

	// Step 4: Stage OSCAR_MEDIA (offline bundle + read-back SHA-256 verification + seeds + zero-secret HTML guide).
	emit(sink, ProgressEvent{
		PhaseIndex: 2, Phase: "stage-media", Percent: 75,
		Message: "Staging OSCAR offline payload and verifying SHA-256 on USB...",
		LogLine: "Staging offline payload and verifying SHA-256 on USB...",
	})
	verifiedSHA, manuals, err := stageOSCARMediaPartition(ctx, sess.MediaMount, spec, extraSeeds, staticNetSummary, sink)
	if err != nil {
		return nil, fmt.Errorf("stage OSCAR_MEDIA: %w", err)
	}
	res.VerifiedBundleSHA = verifiedSHA
	res.BundledManuals = manuals

	// Close/unmount/eject target media cleanly BEFORE writing local-only 0600 handover files.
	emit(sink, ProgressEvent{
		PhaseIndex: 2, Phase: "flush", Percent: 92,
		Message: "Flushing buffers and safely unmounting target media...",
		LogLine: "Flushing and unmounting target media...",
	})
	closed = true
	if err := sess.Close(spec.EjectAfterWrite); err != nil {
		return nil, fmt.Errorf("flush/unmount USB media: %w", err)
	}

	// Step 5: Generate local-only 0600 Technician Handover One-Sheet PDF & confidential HTML Guide (NEVER on USB!).
	nowUTC := time.Now().UTC()
	genUTC := nowUTC.Format(time.RFC3339)
	oneSheetPath := strings.TrimSpace(spec.OneSheetPDFPath)
	if !spec.NoOneSheetPDF && oneSheetPath == "" {
		oneSheetPath = ResolveDefaultOneSheetPDFPath(spec.Hostname, nowUTC)
	}
	if !spec.NoOneSheetPDF && oneSheetPath != "" {
		emit(sink, ProgressEvent{
			PhaseIndex: 2, Phase: "handover", Percent: 96,
			Message: "Generating local-only (0600) 2-page Technician Handover One-Sheet PDF...",
			LogLine: "Generating Technician Handover One-Sheet PDF (local only, 0600): " + oneSheetPath,
		})
		pdfData := OneSheetData{
			Hostname:                   spec.Hostname,
			Username:                   spec.Username,
			InstallProfile:             spec.Profile,
			OperatorUser:               spec.OperatorUser,
			OperatorPasswordPlain:      opPWPlain,
			OperatorPasswordHashedOnly: opPWPlain == "" && spec.OperatorPasswordHash != "",
			LinuxPasswordPlain:         linuxPWPlain,
			LinuxPasswordHashedOnly:    linuxPWPlain == "" && spec.PasswordHash != "",
			RequireSudoPassword:        spec.RequireSudoPassword,
			LUKSPassphrase:             spec.LUKSPassphrase,
			SSHKeysOnly:                spec.SSHKeysOnly,
			SSHKeys:                    spec.SSHKeys,
			OscarWebPasswordPlain:      oscarPWPlain,
			OscarWebPasswordHashedOnly: oscarPWPlain == "" && spec.OscarAdminPasswordHash != "",
			AutoInitOscar:              spec.AutoInitOscar,
			ISOPath:                    spec.ISOPath,
			BundlePath:                 spec.OfflineBundlePath,
			BundleSHA256:               verifiedSHA,
			LanesFile:                  spec.LanesFile,
			SeedDir:                    spec.SeedDir,
			SeedFiles:                  extraSeeds,
			StaticNetworkSummary:       staticNetSummary,
			TargetDesc:                 sess.TargetDesc,
			GeneratedUTC:               genUTC,
			BundledManuals:             manuals,
		}
		if err := WriteTechnicianOneSheetPDF(oneSheetPath, pdfData); err != nil {
			return nil, fmt.Errorf("write One-Sheet PDF: %w", err)
		}
		chownToSudoInvoker(oneSheetPath)
		res.OneSheetPDFPath = oneSheetPath
	}

	if !spec.NoHandoverHTML && spec.HandoverHTMLPath != "" {
		htmlPayload := HandoverHTMLPayload{
			TargetLanguage:        spec.TargetLanguage,
			Hostname:              spec.Hostname,
			InstallProfile:        spec.Profile,
			Username:              spec.Username,
			OperatorUser:          spec.OperatorUser,
			KeyboardLayout:        spec.KeyboardLayout,
			Timezone:              spec.Timezone,
			AutoInitOscar:         spec.AutoInitOscar,
			BundleName:            filepath.Base(spec.OfflineBundlePath),
			BundleSHA256:          verifiedSHA,
			ISOName:               filepath.Base(spec.ISOPath),
			LanesFile:             filepath.Base(spec.LanesFile),
			StaticNetwork:         staticNetSummary,
			GeneratedUTC:          genUTC,
			LinuxPasswordPlain:    linuxPWPlain,
			OscarWebPasswordPlain: oscarPWPlain,
			OperatorPasswordPlain: opPWPlain,
			LUKSPassphrase:        spec.LUKSPassphrase,
		}
		if spec.OfflineBundlePath == "" {
			htmlPayload.BundleName = ""
		}
		if spec.LanesFile == "" {
			htmlPayload.LanesFile = ""
		}
		if err := WriteHandoverHTML(spec.HandoverHTMLPath, htmlPayload, true); err != nil {
			return nil, fmt.Errorf("write local Handover Guide HTML: %w", err)
		}
		chownToSudoInvoker(spec.HandoverHTMLPath)
		res.HandoverHTMLPath = spec.HandoverHTMLPath
	}

	emit(sink, ProgressEvent{
		PhaseIndex: 3, Phase: "done", Percent: 100,
		Message: "OSCAR Bare-Metal Autoinstall USB is ready.",
		LogLine: "SUCCESS: OSCAR Bare-Metal Autoinstall USB ready on " + sess.TargetDesc,
	})
	return res, nil
}

func loadTemplateFile(templateDir, name string) ([]byte, error) {
	if templateDir != "" {
		p := filepath.Join(templateDir, name)
		if data, err := os.ReadFile(p); err == nil {
			return data, nil
		}
	}
	return ReadEmbeddedTemplate(name)
}

func validateMountedUbuntuISO(isoMount, profile string) error {
	efiUpper := filepath.Join(isoMount, "EFI", "boot", "bootx64.efi")
	efiLower := filepath.Join(isoMount, "efi", "boot", "bootx64.efi")
	if !isRegularFile(efiUpper) && !isRegularFile(efiLower) {
		return errors.New("selected ISO does not contain UEFI Secure Boot loader (EFI/boot/bootx64.efi)")
	}
	if !isRegularFile(filepath.Join(isoMount, "boot", "grub", "grub.cfg")) {
		return errors.New("selected ISO does not contain /boot/grub/grub.cfg")
	}

	isoInfo := ""
	if b, err := os.ReadFile(filepath.Join(isoMount, ".disk", "info")); err == nil {
		isoInfo = strings.TrimSpace(string(b))
	}

	casperDir := filepath.Join(isoMount, "casper")
	entries, _ := os.ReadDir(casperDir)
	if profile == ProfileDesktop {
		hasDesktop := false
		for _, e := range entries {
			n := e.Name()
			if strings.HasSuffix(n, ".squashfs") &&
				(strings.HasPrefix(n, "minimal.standard") || strings.Contains(n, "desktop") || n == "filesystem.squashfs") {
				hasDesktop = true
				break
			}
		}
		if strings.Contains(isoInfo, "Ubuntu-Server") || !hasDesktop {
			return fmt.Errorf("selected ISO appears to be Ubuntu Server (missing desktop squashfs; .disk/info=%q) — use an Ubuntu Desktop ISO for --profile desktop", isoInfo)
		}
	} else {
		hasServer := false
		for _, e := range entries {
			if strings.HasPrefix(e.Name(), "ubuntu-server") && strings.HasSuffix(e.Name(), ".squashfs") {
				hasServer = true
				break
			}
		}
		if isoInfo != "" && !strings.Contains(isoInfo, "Ubuntu-Server") && !hasServer {
			return fmt.Errorf("selected ISO appears to be Ubuntu Desktop (.disk/info=%q) — pass --profile desktop or select an Ubuntu Live Server ISO", isoInfo)
		}
	}
	return nil
}

func copyISOTreeToFAT32(ctx context.Context, srcDir, dstDir string, sink ProgressSink) error {
	var totalBytes int64
	_ = filepath.WalkDir(srcDir, func(path string, d fs.DirEntry, err error) error {
		if err != nil || path == srcDir {
			return nil
		}
		if d.Type()&os.ModeSymlink != 0 {
			if d.IsDir() {
				return filepath.SkipDir
			}
			return nil
		}
		if d.IsDir() {
			return nil
		}
		if fi, ierr := d.Info(); ierr == nil && fi.Mode().IsRegular() {
			totalBytes += fi.Size()
		}
		return nil
	})

	startTime := time.Now()
	var copiedBytes int64
	lastEmit := time.Time{}
	onBytes := func(delta int64) {
		copiedBytes += delta
		if sink == nil || totalBytes <= 0 {
			return
		}
		now := time.Now()
		if !lastEmit.IsZero() && now.Sub(lastEmit) < 500*time.Millisecond && copiedBytes < totalBytes {
			return
		}
		lastEmit = now
		pct := 35 + int((copiedBytes*25)/totalBytes)
		if pct > 60 {
			pct = 60
		}
		metrics := fmt.Sprintf("%s / %s", FormatBytesHuman(uint64(max(0, copiedBytes))), FormatBytesHuman(uint64(totalBytes)))
		if elapsed := now.Sub(startTime).Seconds(); elapsed >= 1.0 && copiedBytes > 0 {
			metrics += fmt.Sprintf(" · %.1f MB/s", (float64(copiedBytes)/(1024*1024))/elapsed)
		}
		// Keep LogLine empty on periodic ticks so CLI stderr and GUI 400-line log ring stay clean.
		emit(sink, ProgressEvent{
			PhaseIndex: 1, Phase: "copy-iso", Percent: pct,
			Message: "Copying signed Ubuntu ISO files to UBUNTU_LIVE (FAT32)...",
			Metrics: metrics,
		})
	}

	copyBuf := make([]byte, 1024*1024)
	return filepath.WalkDir(srcDir, func(path string, d fs.DirEntry, err error) error {
		if err != nil {
			return err
		}
		if ctx != nil && ctx.Err() != nil {
			return ctx.Err()
		}
		if path == srcDir {
			return nil
		}
		// Skip symlinks (e.g. Ubuntu ISO's self-referential /ubuntu -> . loop)
		if d.Type()&os.ModeSymlink != 0 {
			if d.IsDir() {
				return filepath.SkipDir
			}
			return nil
		}
		rel, err := filepath.Rel(srcDir, path)
		if err != nil {
			return err
		}
		target := filepath.Join(dstDir, rel)
		if d.IsDir() {
			return os.MkdirAll(target, 0o755)
		}
		fi, err := d.Info()
		if err != nil {
			return err
		}
		if !fi.Mode().IsRegular() {
			return nil
		}
		if fi.Size() > fat32MaxFileBytes {
			return fmt.Errorf("ISO file exceeds FAT32 4 GiB limit: %s (%d bytes)", rel, fi.Size())
		}
		return copyFileWithProgress(ctx, path, target, copyBuf, onBytes)
	})
}

func stageCIDATAPartition(cidataDir, renderedUserData string, spec USBSpec) error {
	if err := os.WriteFile(filepath.Join(cidataDir, "user-data"), []byte(renderedUserData), 0o644); err != nil {
		return err
	}
	for _, name := range []string{
		"meta-data",
		"stage-oscar.sh",
		"oscar-unpack-bundle.py",
		"oscar-wizard",
		"oscar-appliance-console.py",
		"oscar-installer-lib.py",
		"oscar-capture-install-failure.sh",
	} {
		data, err := loadTemplateFile(spec.TemplateDir, name)
		if err != nil {
			return fmt.Errorf("load CIDATA template %s: %w", name, err)
		}
		if err := os.WriteFile(filepath.Join(cidataDir, name), data, 0o644); err != nil {
			return err
		}
	}

	// Stage all 11 locale JSON packs into CIDATA/locales/
	cat, err := i18n.LoadEmbedded()
	if err != nil {
		return err
	}
	localesOut := filepath.Join(cidataDir, "locales")
	if err := os.MkdirAll(localesOut, 0o755); err != nil {
		return err
	}
	bundle := cat.ExportBundle()
	if err := writeJSONFile(filepath.Join(localesOut, "index.json"), bundle.Index); err != nil {
		return err
	}
	for code, pack := range bundle.Packs {
		if err := writeJSONFile(filepath.Join(localesOut, code+".json"), pack); err != nil {
			return err
		}
	}
	// Overlay any newer locale packs extracted from the verified offline OSCAR bundle
	if spec.TemplateDir != "" {
		overrideLocales := filepath.Join(spec.TemplateDir, "locales")
		if entries, rerr := os.ReadDir(overrideLocales); rerr == nil {
			for _, e := range entries {
				if e.IsDir() || !strings.HasSuffix(e.Name(), ".json") {
					continue
				}
				if raw, rerr := os.ReadFile(filepath.Join(overrideLocales, e.Name())); rerr == nil {
					_ = os.WriteFile(filepath.Join(localesOut, e.Name()), raw, 0o644)
				}
			}
		}
	}

	if err := os.WriteFile(filepath.Join(cidataDir, "site-language"), []byte(spec.TargetLanguage+"\n"), 0o644); err != nil {
		return err
	}
	return os.WriteFile(filepath.Join(cidataDir, "site-keyboard"), []byte(spec.KeyboardLayout+"\n"), 0o644)
}

func stageOSCARMediaPartition(ctx context.Context, mediaDir string, spec USBSpec, extraSeeds []string, staticNetSummary string, sink ProgressSink) (verifiedSHA string, manuals []string, err error) {
	seedOut := filepath.Join(mediaDir, "seed")
	if err := os.MkdirAll(seedOut, 0o755); err != nil {
		return "", nil, err
	}
	copyBuf := make([]byte, 1024*1024)

	if spec.OfflineBundlePath != "" {
		base := filepath.Base(spec.OfflineBundlePath)
		dstBundle := filepath.Join(mediaDir, base)
		var bundleTotal int64
		if bfi, serr := os.Stat(spec.OfflineBundlePath); serr == nil {
			bundleTotal = bfi.Size()
		}
		bundleStart := time.Now()
		var bundleCopied int64
		lastEmit := time.Time{}
		onBundleBytes := func(delta int64) {
			bundleCopied += delta
			if sink == nil || bundleTotal <= 0 {
				return
			}
			now := time.Now()
			if !lastEmit.IsZero() && now.Sub(lastEmit) < 500*time.Millisecond && bundleCopied < bundleTotal {
				return
			}
			lastEmit = now
			pct := 75 + int((bundleCopied*9)/bundleTotal)
			if pct > 84 {
				pct = 84
			}
			metrics := fmt.Sprintf("%s / %s", FormatBytesHuman(uint64(max(0, bundleCopied))), FormatBytesHuman(uint64(bundleTotal)))
			if elapsed := now.Sub(bundleStart).Seconds(); elapsed >= 1.0 && bundleCopied > 0 {
				metrics += fmt.Sprintf(" · %.1f MB/s", (float64(bundleCopied)/(1024*1024))/elapsed)
			}
			emit(sink, ProgressEvent{
				PhaseIndex: 2, Phase: "stage-media", Percent: pct,
				Message: "Copying OSCAR offline bundle to USB...",
				Metrics: metrics,
			})
		}
		if err := copyFileWithProgress(ctx, spec.OfflineBundlePath, dstBundle, copyBuf, onBundleBytes); err != nil {
			return "", nil, fmt.Errorf("copy offline bundle to USB: %w", err)
		}
		// Evict Linux page cache for dstBundle (already synced by copyFileWithProgress)
		// so read-back SHA-256 genuinely verifies physical USB flash media!
		dropFilePageCache(dstBundle)
		emit(sink, ProgressEvent{
			PhaseIndex: 2, Phase: "verify-usb", Percent: 85,
			Message: "Verifying SHA-256 of offline bundle on USB...",
			LogLine: "Verifying SHA-256 on USB for " + base,
		})
		srcSHA, err := crypto.SHA256File(spec.OfflineBundlePath)
		if err != nil {
			return "", nil, err
		}
		usbSHA, err := crypto.SHA256File(dstBundle)
		if err != nil {
			return "", nil, err
		}
		if srcSHA != usbSHA {
			return "", nil, fmt.Errorf("USB read-back SHA-256 mismatch for %s (source %s != usb %s)", base, srcSHA, usbSHA)
		}
		verifiedSHA = usbSHA
		if err := os.WriteFile(filepath.Join(mediaDir, base+".sha256"), []byte(fmt.Sprintf("%s *%s\n", usbSHA, base)), 0o644); err != nil {
			return "", nil, err
		}

		// Copy any adjacent operator manual PDFs and release SHA256SUMS.txt
		bundleDir := filepath.Dir(spec.OfflineBundlePath)
		if entries, rerr := os.ReadDir(bundleDir); rerr == nil {
			for _, e := range entries {
				name := e.Name()
				if e.IsDir() {
					continue
				}
				if (strings.HasPrefix(name, "OSCAR-") && strings.HasSuffix(name, ".pdf")) ||
					(strings.HasPrefix(name, "OSCAR-") && strings.HasSuffix(name, "-SHA256SUMS.txt")) {
					if cerr := copyFileBuffered(filepath.Join(bundleDir, name), filepath.Join(mediaDir, name), copyBuf); cerr == nil {
						manuals = append(manuals, name)
					}
				}
			}
		}
	}

	// Copy seed directory & explicit seed files
	if spec.SeedDir != "" {
		if err := copyTreeRegular(spec.SeedDir, seedOut, copyBuf); err != nil {
			return "", nil, fmt.Errorf("copy seed dir: %w", err)
		}
	}
	for _, sf := range extraSeeds {
		if sf == "" {
			continue
		}
		if err := copyFileBuffered(sf, filepath.Join(seedOut, filepath.Base(sf)), copyBuf); err != nil {
			return "", nil, fmt.Errorf("copy seed file %s: %w", sf, err)
		}
	}
	if spec.LanesFile != "" {
		if err := copyFileBuffered(spec.LanesFile, filepath.Join(seedOut, filepath.Base(spec.LanesFile)), copyBuf); err != nil {
			return "", nil, fmt.Errorf("copy lanes file: %w", err)
		}
	}
	if spec.OscarAdminPasswordHash != "" {
		if err := os.WriteFile(filepath.Join(seedOut, "oscar-admin-password.txt"), []byte(spec.OscarAdminPasswordHash+"\n"), 0o600); err != nil {
			return "", nil, err
		}
	}
	if spec.AutoInitOscar {
		ap := fmt.Sprintf("AUTO_INIT_OSCAR=true\nOSCAR_HOSTNAME=%s\nOSCAR_HTTPS_PORT=443\n", spec.Hostname)
		if err := os.WriteFile(filepath.Join(seedOut, "auto-provision.env"), []byte(ap), 0o600); err != nil {
			return "", nil, err
		}
	}

	// Emit zero-password README and zero-password 11-language Interactive Handover Guide HTML on USB
	bootModeDesc := "Safe Default (2-step GRUB confirmation: select 'INSTALL OSCAR' -> 'CONFIRM: ERASE Internal NVMe/SSD')"
	if spec.UnattendedBoot {
		bootModeDesc = "Unattended (auto-starts 5s after USB boot; unplug immediately after install)"
	}
	readme := fmt.Sprintf(`OSCAR Bare-Metal Ubuntu Offline Autoinstall USB
===============================================
Generated UTC:   %s
Install Profile: %s
Boot Mode:       %s
Target Hostname: %s
Admin Username:  %s
Target Language: %s (keyboard: %s, timezone: %s)

Interactive 11-Language Handover Guide (Offline, Zero Passwords):
  Open OSCAR-Handover-Guide.html on this USB drive in any browser.
`, time.Now().UTC().Format(time.RFC3339), spec.Profile, bootModeDesc, spec.Hostname, spec.Username, spec.TargetLanguage, spec.KeyboardLayout, spec.Timezone)
	if err := os.WriteFile(filepath.Join(mediaDir, "README-BARE-METAL-INSTALL.txt"), []byte(readme), 0o644); err != nil {
		return "", nil, err
	}

	if !spec.NoHandoverHTML {
		pubPayload := HandoverHTMLPayload{
			TargetLanguage: spec.TargetLanguage,
			Hostname:       spec.Hostname,
			InstallProfile: spec.Profile,
			Username:       spec.Username,
			OperatorUser:   spec.OperatorUser,
			KeyboardLayout: spec.KeyboardLayout,
			Timezone:       spec.Timezone,
			AutoInitOscar:  spec.AutoInitOscar,
			BundleName:     filepath.Base(spec.OfflineBundlePath),
			BundleSHA256:   verifiedSHA,
			ISOName:        filepath.Base(spec.ISOPath),
			LanesFile:      filepath.Base(spec.LanesFile),
			StaticNetwork:  staticNetSummary,
		}
		if spec.OfflineBundlePath == "" {
			pubPayload.BundleName = ""
		}
		if spec.LanesFile == "" {
			pubPayload.LanesFile = ""
		}
		// CRITICAL: includeSecrets=false ensures ZERO passwords are ever written to the USB drive!
		if err := WriteHandoverHTML(filepath.Join(mediaDir, "OSCAR-Handover-Guide.html"), pubPayload, false); err != nil {
			return "", nil, fmt.Errorf("emit public USB Handover HTML: %w", err)
		}
	}

	return verifiedSHA, manuals, nil
}

func isRegularFile(p string) bool {
	fi, err := os.Stat(p)
	return err == nil && fi.Mode().IsRegular()
}

const periodicFlushIntervalBytes int64 = 32 * 1024 * 1024

func copyFileBuffered(src, dst string, buf []byte) error {
	return copyFileWithProgress(context.Background(), src, dst, buf, nil)
}

func copyFileWithProgress(ctx context.Context, src, dst string, buf []byte, onBytes func(int64)) error {
	if err := os.MkdirAll(filepath.Dir(dst), 0o755); err != nil {
		return err
	}
	in, err := os.Open(src)
	if err != nil {
		return err
	}
	defer in.Close()
	out, err := os.OpenFile(dst, os.O_WRONLY|os.O_CREATE|os.O_TRUNC, 0o644)
	if err != nil {
		return err
	}
	if len(buf) == 0 {
		buf = make([]byte, 1024*1024)
	}
	var totalWritten int64
	var sinceFlush int64
	for {
		if ctx != nil && ctx.Err() != nil {
			_ = out.Close()
			return ctx.Err()
		}
		nr, rerr := in.Read(buf)
		if nr > 0 {
			nw, werr := out.Write(buf[:nr])
			if nw > 0 {
				totalWritten += int64(nw)
				sinceFlush += int64(nw)
				if onBytes != nil {
					onBytes(int64(nw))
				}
			}
			if werr != nil {
				_ = out.Close()
				return werr
			}
			if nw != nr {
				_ = out.Close()
				return io.ErrShortWrite
			}
			if sinceFlush >= periodicFlushIntervalBytes {
				if serr := syncAndDropPageCache(out); serr != nil {
					_ = out.Close()
					return serr
				}
				sinceFlush = 0
			}
		}
		if rerr == io.EOF {
			break
		}
		if rerr != nil {
			_ = out.Close()
			return rerr
		}
	}
	// Flush large files (>= 16 MiB) before closing so physical USB flash writes settle
	// incrementally instead of accumulating gigabytes in Linux dirty page cache.
	if totalWritten >= 16*1024*1024 {
		if serr := syncAndDropPageCache(out); serr != nil {
			_ = out.Close()
			return serr
		}
	}
	return out.Close()
}

func copyTreeRegular(srcDir, dstDir string, buf []byte) error {
	return filepath.WalkDir(srcDir, func(path string, d fs.DirEntry, err error) error {
		if err != nil || path == srcDir {
			return err
		}
		if d.Type()&os.ModeSymlink != 0 {
			return nil
		}
		rel, err := filepath.Rel(srcDir, path)
		if err != nil {
			return err
		}
		target := filepath.Join(dstDir, rel)
		if d.IsDir() {
			return os.MkdirAll(target, 0o755)
		}
		return copyFileBuffered(path, target, buf)
	})
}

func writeJSONFile(path string, v any) error {
	data, err := jsonMarshalBytes(v)
	if err != nil {
		return err
	}
	return os.WriteFile(path, data, 0o644)
}

// ResolveDefaultOneSheetPDFPath computes the default local-only 0600 Technician Handover
// One-Sheet PDF destination matching the retired create-autoinstall-usb.sh convention:
// ~/Desktop/OSCAR-Install-OneSheet-<hostname>-<YYYYMMDDTHHMMSSZ>.pdf (falling back to ~/).
// Under sudo on Linux/macOS, it resolves SUDO_USER's home directory so the invoking admin owns it.
func ResolveDefaultOneSheetPDFPath(hostname string, now time.Time) string {
	return resolveDefaultOneSheetPDFPathForHome(resolveInvokerHomeDir(), hostname, now)
}

func resolveDefaultOneSheetPDFPathForHome(home, hostname string, now time.Time) string {
	base := strings.TrimSpace(home)
	if base != "" {
		desk := filepath.Join(base, "Desktop")
		if fi, err := os.Lstat(desk); err == nil && fi.IsDir() && fi.Mode()&os.ModeSymlink == 0 {
			base = desk
		}
	}
	if base == "" {
		base = "."
	}
	host := strings.TrimSpace(hostname)
	if host == "" {
		host = "oscar-host"
	}
	slug := strings.Map(func(r rune) rune {
		if (r >= 'a' && r <= 'z') || (r >= 'A' && r <= 'Z') || (r >= '0' && r <= '9') || r == '-' || r == '.' {
			return r
		}
		return '_'
	}, host)
	if now.IsZero() {
		now = time.Now().UTC()
	}
	ts := now.UTC().Format("20060102T150405Z")
	return filepath.Join(base, fmt.Sprintf("OSCAR-Install-OneSheet-%s-%s.pdf", slug, ts))
}

func resolveInvokerHomeDir() string {
	if runtime.GOOS != "windows" && os.Geteuid() == 0 {
		if sudoUser := strings.TrimSpace(os.Getenv("SUDO_USER")); sudoUser != "" && sudoUser != "root" {
			if u, err := user.Lookup(sudoUser); err == nil && u.HomeDir != "" {
				return u.HomeDir
			}
		}
	}
	home, _ := os.UserHomeDir()
	return home
}

func chownToSudoInvoker(path string) {
	if runtime.GOOS == "windows" || os.Geteuid() != 0 || strings.TrimSpace(path) == "" {
		return
	}
	uid, gid := -1, -1
	if uidStr := strings.TrimSpace(os.Getenv("SUDO_UID")); uidStr != "" {
		if parsed, err := strconv.Atoi(uidStr); err == nil && parsed > 0 {
			uid = parsed
		}
	}
	if gidStr := strings.TrimSpace(os.Getenv("SUDO_GID")); gidStr != "" {
		if parsed, err := strconv.Atoi(gidStr); err == nil && parsed >= 0 {
			gid = parsed
		}
	}
	if uid <= 0 {
		if sudoUser := strings.TrimSpace(os.Getenv("SUDO_USER")); sudoUser != "" && sudoUser != "root" {
			if u, err := user.Lookup(sudoUser); err == nil {
				if parsedU, err := strconv.Atoi(u.Uid); err == nil && parsedU > 0 {
					uid = parsedU
				}
				if parsedG, err := strconv.Atoi(u.Gid); err == nil && parsedG >= 0 {
					gid = parsedG
				}
			}
		}
	}
	if uid > 0 && gid >= 0 {
		_ = os.Chown(path, uid, gid)
		_ = os.Chmod(path, 0o600)
	}
}
