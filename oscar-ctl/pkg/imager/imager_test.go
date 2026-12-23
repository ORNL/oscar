package imager

import (
	"bytes"
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"testing"
	"time"

	"github.com/ORNL/oscar/oscar-ctl/pkg/crypto"
)

func TestEmbeddedCIDATATemplatesSyncedWithRepo(t *testing.T) {
	canonicalDir := filepath.Join("..", "..", "..", "dist", "release", "ubuntu", "autoinstall")
	if _, err := os.Stat(canonicalDir); err != nil {
		t.Skip("canonical autoinstall dir not present outside repo checkout")
	}
	for _, name := range EmbeddedTemplateNames {
		emb, err := ReadEmbeddedTemplate(name)
		if err != nil {
			t.Fatalf("read embedded template %s: %v", name, err)
		}
		diskPath := filepath.Join(canonicalDir, name)
		if name == "oscar-installer-lib.py" {
			diskPath = filepath.Join(canonicalDir, "..", name)
		}
		disk, err := os.ReadFile(diskPath)
		if err != nil {
			t.Fatalf("read repo template %s: %v", name, err)
		}
		if !bytes.Equal(emb, disk) {
			t.Errorf("embedded template %s drifted from dist/release/ubuntu/autoinstall/%s", name, name)
		}
	}
}

func TestRenderUserDataServerAndDesktopParity(t *testing.T) {
	tpl, err := ReadEmbeddedTemplate("user-data.yaml")
	if err != nil {
		t.Fatal(err)
	}
	adminHash, err := crypto.HashLinuxSHA512Crypt("StrongPortalAdmin!2026")
	if err != nil {
		t.Fatal(err)
	}
	opHash, err := crypto.HashLinuxSHA512Crypt("LocalOperator!2026")
	if err != nil {
		t.Fatal(err)
	}

	// 1. Server profile with LUKS2 + SSH keys only + require-sudo-password
	srvSpec := USBSpec{
		Profile:             ProfileServer,
		Hostname:            "portal-gate-01",
		Username:            "siteadmin",
		PasswordHash:        adminHash,
		LUKSPassphrase:      "StrongLuksDiskPass!2026",
		RequireSudoPassword: true,
		SSHKeys:             []string{"ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIMockKey admin@portal"},
		SSHKeysOnly:         true,
		TargetLanguage:      "es",
		KeyboardLayout:      "es",
		Timezone:            "America/New_York",
	}
	srvYAML, err := RenderUserData(string(tpl), srvSpec)
	if err != nil {
		t.Fatalf("RenderUserData server failed: %v", err)
	}
	for _, want := range []string{
		"locale: es_ES.UTF-8",
		"timezone: America/New_York",
		"layout: es",
		"hostname: portal-gate-01",
		"username: siteadmin",
		`"StrongLuksDiskPass!2026"`,
		"allow-pw: false",
		"PasswordAuthentication no",
		`stage-oscar.sh" "siteadmin"`,
		"oscar-autoprovision.service",
	} {
		if !strings.Contains(srvYAML, want) {
			t.Errorf("server user-data missing expected snippet: %s", want)
		}
	}
	if strings.Contains(srvYAML, `<<"PYZ"`) {
		t.Fatal("user-data must never embed inline PYZ heredocs")
	}
	if strings.Contains(srvYAML, "NOPASSWD:ALL") {
		t.Fatal("require-sudo-password=true must strip NOPASSWD sudoers rule")
	}

	// 2. Desktop profile
	deskSpec := USBSpec{
		Profile:              ProfileDesktop,
		Hostname:             "workstation-01",
		Username:             "oscaradmin",
		PasswordHash:         adminHash,
		OperatorUser:         "gateop",
		OperatorPasswordHash: opHash,
		TargetLanguage:       "ar",
		KeyboardLayout:       "ara",
		Timezone:             "UTC",
	}
	deskYAML, err := RenderUserData(string(tpl), deskSpec)
	if err != nil {
		t.Fatalf("RenderUserData desktop failed: %v", err)
	}
	for _, want := range []string{
		"id: ubuntu-desktop-minimal",
		"renderer: NetworkManager",
		"install-server: false",
		"gateop:" + opHash,
		`"RequestedLocales":`,
		`Exec=/usr/local/bin/oscar-open-console`,
		"OSCAR-First-Boot-Setup.desktop",
	} {
		if !strings.Contains(deskYAML, want) {
			t.Errorf("desktop user-data missing expected snippet: %s", want)
		}
	}
}

func TestPatchGrubCfgSafeDefaultAndUnattended(t *testing.T) {
	isoCases := []struct {
		name string
		orig string
		want []string
	}{
		{
			name: "ubuntu-24.04-server",
			orig: `set timeout=30
menuentry "Try or Install Ubuntu Server" {
	set gfxpayload=keep
	linux	/casper/vmlinuz  ---
	initrd	/casper/initrd
}
menuentry "Ubuntu Server with the HWE kernel" {
	set gfxpayload=keep
	linux	/casper/hwe-vmlinuz  ---
	initrd	/casper/hwe-initrd
}
`,
			want: []string{"/casper/vmlinuz", "/casper/hwe-vmlinuz", "(HWE kernel)"},
		},
		{
			name: "ubuntu-26.04-desktop",
			orig: `set timeout=30
menuentry "Try or Install Ubuntu" {
    set gfxpayload=keep
    linux  /casper/vmlinuz  --- quiet splash
    initrd /casper/initrd
}
menuentry "Ubuntu (safe graphics)" {
    set gfxpayload=keep
    linux  /casper/vmlinuz nomodeset  --- quiet splash
    initrd /casper/initrd
}
`,
			want: []string{"/casper/vmlinuz", "nomodeset", "(safe graphics)"},
		},
	}

	for _, tc := range isoCases {
		t.Run(tc.name+"-safe-default", func(t *testing.T) {
			tmp := t.TempDir()
			grubPath := filepath.Join(tmp, "grub.cfg")
			if err := os.WriteFile(grubPath, []byte(tc.orig), 0o644); err != nil {
				t.Fatal(err)
			}
			if err := PatchGrubCfg(grubPath, false); err != nil {
				t.Fatalf("PatchGrubCfg(safe) failed: %v", err)
			}
			patched, _ := os.ReadFile(grubPath)
			s := string(patched)
			for _, needle := range append([]string{
				"set default=0",
				"set timeout=30",
				`menuentry "Cancel - Boot Existing OS (Safe Default)"`,
				`submenu "INSTALL OSCAR (ERASES Internal NVMe/SSD) ->"`,
				`menuentry "Cancel - Go Back / Boot Existing OS"`,
				`menuentry "CONFIRM: ERASE Internal NVMe/SSD & Install OSCAR"`,
				"autoinstall ds=nocloud",
				"usb-storage.quirks=0bda:9210:u",
				"usbcore.quirks=0bda:9210:k",
			}, tc.want...) {
				if !strings.Contains(s, needle) {
					t.Fatalf("safe-default grub.cfg missing %q:\n%s", needle, s)
				}
			}
			if strings.Contains(s, "Try or Install Ubuntu") {
				t.Fatalf("safe-default grub.cfg must replace misleading 'Try or Install Ubuntu' label:\n%s", s)
			}
			// Idempotent second pass
			if err := PatchGrubCfg(grubPath, false); err != nil {
				t.Fatalf("second PatchGrubCfg(safe) failed: %v", err)
			}
			patched2, _ := os.ReadFile(grubPath)
			if string(patched2) != s {
				t.Fatal("PatchGrubCfg(safe) was not idempotent")
			}
			// Mode mismatch refusal
			if err := PatchGrubCfg(grubPath, true); err == nil {
				t.Fatal("expected PatchGrubCfg to reject patching safe grub.cfg as unattended")
			}
		})

		t.Run(tc.name+"-unattended", func(t *testing.T) {
			tmp := t.TempDir()
			grubPath := filepath.Join(tmp, "grub.cfg")
			if err := os.WriteFile(grubPath, []byte(tc.orig), 0o644); err != nil {
				t.Fatal(err)
			}
			if err := PatchGrubCfg(grubPath, true); err != nil {
				t.Fatalf("PatchGrubCfg(unattended) failed: %v", err)
			}
			patched, _ := os.ReadFile(grubPath)
			s := string(patched)
			for _, needle := range append([]string{
				"set default=0",
				"set timeout=5",
				`menuentry "INSTALL OSCAR (Unattended - ERASES Internal NVMe/SSD)"`,
				"autoinstall ds=nocloud",
				"usb-storage.quirks=0bda:9210:u",
				"usbcore.quirks=0bda:9210:k",
			}, tc.want...) {
				if !strings.Contains(s, needle) {
					t.Fatalf("unattended grub.cfg missing %q:\n%s", needle, s)
				}
			}
			if err := PatchGrubCfg(grubPath, true); err != nil {
				t.Fatalf("second PatchGrubCfg(unattended) failed: %v", err)
			}
			patched2, _ := os.ReadFile(grubPath)
			if string(patched2) != s {
				t.Fatal("PatchGrubCfg(unattended) was not idempotent")
			}
			if runtime.GOOS != "windows" {
				link := filepath.Join(tmp, "grub-link.cfg")
				_ = os.Symlink(grubPath, link)
				if err := PatchGrubCfg(link, true); err == nil {
					t.Fatal("expected PatchGrubCfg to refuse symlink")
				}
			}
		})
	}
}

func TestBuildWiFiSeedEnvNeverStoresPlaintextForWPA2(t *testing.T) {
	env, err := BuildWiFiSeedEnv("PortalBench-5G", "SuperSecretWiFi!2026", "wpa2-psk", "us", true)
	if err != nil {
		t.Fatalf("BuildWiFiSeedEnv wpa2-psk failed: %v", err)
	}
	if strings.Contains(env, "SuperSecretWiFi!2026") {
		t.Fatal("WPA2-PSK seed MUST NEVER contain plaintext passphrase")
	}
	if !strings.Contains(env, `WIFI_SSID="PortalBench-5G"`) ||
		!strings.Contains(env, `WIFI_COUNTRY="US"`) ||
		!strings.Contains(env, `WIFI_HIDDEN="true"`) ||
		!strings.Contains(env, `WIFI_PSK="`) {
		t.Fatalf("unexpected wifi.env:\n%s", env)
	}
	if _, err := BuildWiFiSeedEnv("Test", "short", "wpa2-psk", "US", false); err == nil {
		t.Fatal("expected short WPA2 passphrase to fail")
	}
	if _, err := BuildWiFiSeedEnv("Test", "ValidPass!2026", "wpa2-psk", "USA", false); err == nil {
		t.Fatal("expected 3-letter country code to fail")
	}
}

func TestQRAndHandoverPDFAndHandoverHTML(t *testing.T) {
	// 1. QR matrix & SVG
	mat, err := GenerateQRMatrix("https://oscar.local/")
	if err != nil {
		t.Fatalf("GenerateQRMatrix: %v", err)
	}
	if len(mat) != 25 || len(mat[0]) != 25 {
		t.Fatalf("expected Version 2 (25x25) QR matrix for 20-byte URL, got %dx%d", len(mat), len(mat[0]))
	}
	svg, err := RenderQRSVG("https://oscar.local/")
	if err != nil || !strings.HasPrefix(svg, "<svg ") {
		t.Fatalf("RenderQRSVG failed: err=%v", err)
	}

	// 2. 2-page Technician Handover One-Sheet PDF (0600 local-only)
	tmp := t.TempDir()
	pdfPath := filepath.Join(tmp, "onesheet.pdf")
	err = WriteTechnicianOneSheetPDF(pdfPath, OneSheetData{
		Hostname:              "portal-01",
		Username:              "oscaradmin",
		InstallProfile:        ProfileDesktop,
		OperatorUser:          "oscarop",
		OperatorPasswordPlain: "OpPass123456!",
		LinuxPasswordPlain:    "LinuxAdmPass!2026",
		OscarWebPasswordPlain: "OscarWebAdmin!2026",
		LUKSPassphrase:        "LuksBootPass!2026",
		AutoInitOscar:         true,
		BundleSHA256:          strings.Repeat("a", 64),
	})
	if err != nil {
		t.Fatalf("WriteTechnicianOneSheetPDF: %v", err)
	}
	pdfBytes, err := os.ReadFile(pdfPath)
	if err != nil {
		t.Fatal(err)
	}
	if !bytes.HasPrefix(pdfBytes, []byte("%PDF-1.4\n")) ||
		!bytes.Contains(pdfBytes, []byte("/Count 2")) ||
		!bytes.Contains(pdfBytes, []byte("DO NOT CHANGE THESE BIOS / UEFI SETTINGS")) ||
		!bytes.Contains(pdfBytes, []byte("LinuxAdmPass!2026")) ||
		!bytes.Contains(pdfBytes, []byte("%%EOF")) {
		t.Fatal("generated PDF failed structural or content verification")
	}
	if runtime.GOOS != "windows" {
		fi, _ := os.Stat(pdfPath)
		if fi.Mode().Perm() != 0o600 {
			t.Fatalf("expected 0600 permissions on local One-Sheet PDF, got %04o", fi.Mode().Perm())
		}
	}

	// 3. Zero-secret USB HTML vs Confidential Local 0600 HTML
	usbHTMLPath := filepath.Join(tmp, "usb-guide.html")
	localHTMLPath := filepath.Join(tmp, "local-guide.html")
	payload := HandoverHTMLPayload{
		TargetLanguage:        "ar",
		Hostname:              "portal-01",
		InstallProfile:        ProfileServer,
		Username:              "oscaradmin",
		LinuxPasswordPlain:    "UltraSecretLinux!2026",
		OscarWebPasswordPlain: "UltraSecretWeb!2026",
		LUKSPassphrase:        "UltraSecretLuks!2026",
	}
	if err := WriteHandoverHTML(usbHTMLPath, payload, false); err != nil {
		t.Fatalf("WriteHandoverHTML public: %v", err)
	}
	usbHTML, _ := os.ReadFile(usbHTMLPath)
	if bytes.Contains(usbHTML, []byte("UltraSecretLinux!2026")) ||
		bytes.Contains(usbHTML, []byte("UltraSecretWeb!2026")) ||
		bytes.Contains(usbHTML, []byte("UltraSecretLuks!2026")) {
		t.Fatal("PUBLIC USB Handover HTML leaked secrets!")
	}
	if !bytes.Contains(usbHTML, []byte(`lang="ar" dir="rtl"`)) {
		t.Fatal("expected Arabic RTL attributes in Handover HTML")
	}

	if err := WriteHandoverHTML(localHTMLPath, payload, true); err != nil {
		t.Fatalf("WriteHandoverHTML local confidential: %v", err)
	}
	localHTML, _ := os.ReadFile(localHTMLPath)
	if !bytes.Contains(localHTML, []byte("UltraSecretLinux!2026")) {
		t.Fatal("local confidential Handover HTML missing credentials")
	}
	if runtime.GOOS != "windows" {
		fi, _ := os.Stat(localHTMLPath)
		if fi.Mode().Perm() != 0o600 {
			t.Fatalf("expected 0600 permissions on confidential local Handover HTML, got %04o", fi.Mode().Perm())
		}
	}
}

func TestResolveDefaultOneSheetPDFPath(t *testing.T) {
	fixed := time.Date(2026, 12, 22, 15, 4, 5, 0, time.UTC)

	// 1. When Desktop exists as a real directory, default path lands under ~/Desktop
	homeWithDesk := t.TempDir()
	deskDir := filepath.Join(homeWithDesk, "Desktop")
	if err := os.MkdirAll(deskDir, 0o755); err != nil {
		t.Fatal(err)
	}
	gotDesk := resolveDefaultOneSheetPDFPathForHome(homeWithDesk, "portal-gate-01", fixed)
	wantDesk := filepath.Join(deskDir, "OSCAR-Install-OneSheet-portal-gate-01-20261222T150405Z.pdf")
	if gotDesk != wantDesk {
		t.Fatalf("expected Desktop path %q, got %q", wantDesk, gotDesk)
	}

	// 2. When Desktop does not exist, falls back to home directory & sanitizes hostname
	homeNoDesk := t.TempDir()
	gotHome := resolveDefaultOneSheetPDFPathForHome(homeNoDesk, "gate/01 bad!", fixed)
	wantHome := filepath.Join(homeNoDesk, "OSCAR-Install-OneSheet-gate_01_bad_-20261222T150405Z.pdf")
	if gotHome != wantHome {
		t.Fatalf("expected fallback home path %q, got %q", wantHome, gotHome)
	}

	// 3. Empty hostname defaults to oscar-host
	gotEmpty := resolveDefaultOneSheetPDFPathForHome(homeNoDesk, "", fixed)
	wantEmpty := filepath.Join(homeNoDesk, "OSCAR-Install-OneSheet-oscar-host-20261222T150405Z.pdf")
	if gotEmpty != wantEmpty {
		t.Fatalf("expected default hostname path %q, got %q", wantEmpty, gotEmpty)
	}

	// 4. Symlinked Desktop is ignored (falls back to home dir)
	if runtime.GOOS != "windows" {
		homeLinkDesk := t.TempDir()
		otherDir := t.TempDir()
		_ = os.Symlink(otherDir, filepath.Join(homeLinkDesk, "Desktop"))
		gotLink := resolveDefaultOneSheetPDFPathForHome(homeLinkDesk, "portal-01", fixed)
		wantLink := filepath.Join(homeLinkDesk, "OSCAR-Install-OneSheet-portal-01-20261222T150405Z.pdf")
		if gotLink != wantLink {
			t.Fatalf("expected symlinked Desktop to be skipped -> %q, got %q", wantLink, gotLink)
		}
	}
}
