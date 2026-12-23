package imager

import (
	"fmt"
	"regexp"
	"strings"
)

const (
	ProfileServer  = "server"
	ProfileDesktop = "desktop"

	ConfirmEraseUSB = "ERASE-USB"

	// Retail 8 GB sticks report ~7.2-7.5 GiB; retail 16 GB sticks report ~14.4-14.9 GiB.
	// Using 7 GiB (server, ~4.4 GiB payload) and 13 GiB (desktop, ~7.5 GiB payload) accepts
	// every standard retail 8 GB / 16 GB USB flash drive while preserving >2.5-5 GiB headroom.
	minUSBBytesServer  = 7 * 1024 * 1024 * 1024
	minUSBBytesDesktop = 13 * 1024 * 1024 * 1024
	minDisplayUSBBytes = 2 * 1024 * 1024 * 1024
)

var (
	validLinuxUserRe = regexp.MustCompile(`^[a-z_][a-z0-9_-]{0,30}$`)
	validHostnameRe  = regexp.MustCompile(`^[a-zA-Z0-9]([a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?$`)
	secretRedactRe   = regexp.MustCompile(`(?i)(password|passphrase|secret|token|key)\s*[:=]\s*\S+`)
)

// DriveInfo describes a candidate removable USB drive safe for imaging.
type DriveInfo struct {
	ID         string `json:"id"`
	Label      string `json:"label"`
	SizeBytes  uint64 `json:"sizeBytes"`
	SizeHuman  string `json:"sizeHuman"`
	Bus        string `json:"bus"`
	Serial     string `json:"serial,omitempty"`
	IsReadOnly bool   `json:"isReadOnly,omitempty"`
}

// ProgressEvent conveys structured, secret-redacted build progress to CLI/Wails UI.
type ProgressEvent struct {
	PhaseIndex int    `json:"phaseIndex"`
	Phase      string `json:"phase"`
	Percent    int    `json:"percent"`
	Message    string `json:"message,omitempty"`
	Metrics    string `json:"metrics,omitempty"`
	LogLine    string `json:"logLine,omitempty"`
}

// ProgressSink receives progress updates during imaging or local installation.
type ProgressSink func(ProgressEvent)

// RedactLogLine strips any accidental key/password tokens before emitting logs.
func RedactLogLine(line string) string {
	return secretRedactRe.ReplaceAllString(strings.TrimRight(line, "\r\n"), "$1=[REDACTED]")
}

// USBSpec configures a bare-metal UEFI Secure Boot Ubuntu + OSCAR autoinstall USB build.
type USBSpec struct {
	Profile           string   `json:"profile"` // "server" or "desktop"
	ISOPath           string   `json:"isoPath"`
	OfflineBundlePath string   `json:"offlineBundlePath,omitempty"`
	DeviceID          string   `json:"deviceId,omitempty"`
	OutputImage       string   `json:"outputImage,omitempty"`
	ImageSizeGiB      int      `json:"imageSizeGiB,omitempty"`
	ConfirmToken      string   `json:"confirmToken"`
	TemplateDir       string   `json:"templateDir,omitempty"`

	// Target OS identity & security
	Hostname             string   `json:"hostname"`
	Username             string   `json:"username"`
	PasswordPlain        string   `json:"-"`
	PasswordHash         string   `json:"passwordHash,omitempty"`
	OperatorUser         string   `json:"operatorUser,omitempty"`
	OperatorPassword     string   `json:"-"`
	OperatorPasswordHash string   `json:"operatorPasswordHash,omitempty"`
	LUKSPassphrase       string   `json:"-"`
	RequireSudoPassword  bool     `json:"requireSudoPassword,omitempty"`
	SSHKeys              []string `json:"sshKeys,omitempty"`
	SSHKeysOnly          bool     `json:"sshKeysOnly,omitempty"`

	// OSCAR site settings
	OscarAdminPassword     string   `json:"-"`
	OscarAdminPasswordHash string   `json:"oscarAdminPasswordHash,omitempty"`
	AutoInitOscar          bool     `json:"autoInitOscar,omitempty"`
	LanesFile              string   `json:"lanesFile,omitempty"`
	SeedDir                string   `json:"seedDir,omitempty"`
	SeedFiles              []string `json:"seedFiles,omitempty"`

	// Network & optional Wi-Fi
	StaticIP     string `json:"staticIp,omitempty"`
	Gateway      string `json:"gateway,omitempty"`
	DNS          string `json:"dns,omitempty"`
	NTP          string `json:"ntp,omitempty"`
	WiFiSSID     string `json:"wifiSsid,omitempty"`
	WiFiPassword string `json:"-"`
	WiFiSecurity string `json:"wifiSecurity,omitempty"` // wpa2-psk | wpa3-sae | open
	WiFiCountry  string `json:"wifiCountry,omitempty"`
	WiFiHidden   bool   `json:"wifiHidden,omitempty"`

	// Localization
	TargetLanguage string `json:"targetLanguage,omitempty"`
	KeyboardLayout string `json:"keyboardLayout,omitempty"`
	Timezone       string `json:"timezone,omitempty"`

	// Local workstation handover outputs (NEVER written to USB)
	OneSheetPDFPath  string `json:"oneSheetPdfPath,omitempty"`
	NoOneSheetPDF    bool   `json:"noOneSheetPdf,omitempty"`
	HandoverHTMLPath string `json:"handoverHtmlPath,omitempty"`
	NoHandoverHTML   bool   `json:"noHandoverHtml,omitempty"`
	EjectAfterWrite  bool   `json:"ejectAfterWrite,omitempty"`

	// UnattendedBoot disables the default 2-step GRUB safe-boot confirmation menu
	// (opt-in CLI-only flag for automated KVM CI and bulk blank-server rack imaging).
	UnattendedBoot bool `json:"unattendedBoot,omitempty"`
}

// BuildResult summarizes a completed USB or image build.
type BuildResult struct {
	Target              string   `json:"target"`
	Profile             string   `json:"profile"`
	Hostname            string   `json:"hostname"`
	VerifiedBundleSHA   string   `json:"verifiedBundleSha256,omitempty"`
	BundledManuals      []string `json:"bundledManuals,omitempty"`
	OneSheetPDFPath     string   `json:"oneSheetPdfPath,omitempty"`
	HandoverHTMLPath    string   `json:"handoverHtmlPath,omitempty"`
	GeneratedLinuxPW    bool     `json:"generatedLinuxPassword,omitempty"`
	GeneratedOperatorPW bool     `json:"generatedOperatorPassword,omitempty"`
}

// FormatBytesHuman returns a human-readable size string (e.g. "32.0 GB").
func FormatBytesHuman(n uint64) string {
	const (
		kb = 1024
		mb = 1024 * kb
		gb = 1024 * mb
	)
	switch {
	case n >= gb:
		return fmt.Sprintf("%.1f GB", float64(n)/float64(gb))
	case n >= mb:
		return fmt.Sprintf("%.1f MB", float64(n)/float64(mb))
	default:
		return fmt.Sprintf("%d KB", n/kb)
	}
}

// ValidLinuxUsername reports whether u matches Ubuntu's POSIX account name rules.
func ValidLinuxUsername(u string) bool {
	return validLinuxUserRe.MatchString(u)
}

// ValidHostname reports whether h is a valid RFC 1123 host label.
func ValidHostname(h string) bool {
	return validHostnameRe.MatchString(h)
}

func emit(sink ProgressSink, ev ProgressEvent) {
	if sink == nil {
		return
	}
	if ev.LogLine != "" {
		ev.LogLine = RedactLogLine(ev.LogLine)
	}
	sink(ev)
}
