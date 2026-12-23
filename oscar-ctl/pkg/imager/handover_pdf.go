package imager

import (
	"bytes"
	"fmt"
	"os"
	"path/filepath"
	"regexp"
	"strings"
	"time"
)

// OneSheetData carries all fields rendered into the local-only (0600) 2-page duplex
// Technician Handover One-Sheet PDF (NEVER written to the USB drive).
type OneSheetData struct {
	Hostname                   string
	Username                   string
	InstallProfile             string
	OperatorUser               string
	OperatorPasswordPlain      string
	OperatorPasswordHashedOnly bool
	LinuxPasswordPlain         string
	LinuxPasswordHashedOnly    bool
	RequireSudoPassword        bool
	LUKSPassphrase             string
	SSHKeysOnly                bool
	SSHKeys                    []string
	OscarWebPasswordPlain      string
	OscarWebPasswordHashedOnly bool
	AutoInitOscar              bool
	ISOPath                    string
	BundlePath                 string
	BundleSHA256               string
	LanesFile                  string
	SeedDir                    string
	SeedFiles                  []string
	StaticNetworkSummary       string
	BackupKeySummary           string
	TargetDesc                 string
	GeneratedUTC               string
	BundledManuals             []string
	OscarVersion               string
}

var oscarVerFromBundleRe = regexp.MustCompile(`(?i)oscar-([0-9]+\.[0-9]+\.[0-9]+[^\s/\\]*?)-ubuntu`)

type pdfRGB struct{ r, g, b float64 }

type pdfCanvas struct {
	cmds []string
	curY float64
}

func (c *pdfCanvas) setFill(col pdfRGB) {
	c.cmds = append(c.cmds, fmt.Sprintf("%.3f %.3f %.3f rg", col.r, col.g, col.b))
}

func (c *pdfCanvas) setStroke(col pdfRGB) {
	c.cmds = append(c.cmds, fmt.Sprintf("%.3f %.3f %.3f RG", col.r, col.g, col.b))
}

func (c *pdfCanvas) rect(x, y, w, h float64, fill *pdfRGB, stroke *pdfRGB, lw float64) {
	c.cmds = append(c.cmds, "q")
	if stroke != nil {
		c.cmds = append(c.cmds, fmt.Sprintf("%.2f w", lw))
		c.setStroke(*stroke)
	}
	if fill != nil {
		c.setFill(*fill)
	}
	op := "S"
	if fill != nil && stroke != nil {
		op = "B"
	} else if fill != nil {
		op = "f"
	}
	c.cmds = append(c.cmds, fmt.Sprintf("%.2f %.2f %.2f %.2f re %s", x, y, w, h, op))
	c.cmds = append(c.cmds, "Q")
}

func (c *pdfCanvas) line(x1, y1, x2, y2 float64, stroke pdfRGB, lw float64) {
	c.cmds = append(c.cmds, "q")
	c.cmds = append(c.cmds, fmt.Sprintf("%.2f w", lw))
	c.setStroke(stroke)
	c.cmds = append(c.cmds, fmt.Sprintf("%.2f %.2f m %.2f %.2f l S", x1, y1, x2, y2))
	c.cmds = append(c.cmds, "Q")
}

func (c *pdfCanvas) text(x, y float64, text, font string, size float64, col pdfRGB) {
	c.cmds = append(c.cmds, "q")
	c.setFill(col)
	c.cmds = append(c.cmds, fmt.Sprintf("BT /%s %.1f Tf 1 0 0 1 %.2f %.2f Tm (%s) Tj ET", font, size, x, y, pdfEscape(text)))
	c.cmds = append(c.cmds, "Q")
}

func (c *pdfCanvas) sectionHeader(marginL, contentW float64, title string, bg, white pdfRGB) {
	const h = 16.5
	c.rect(marginL, c.curY-h, contentW, h, &bg, nil, 0.6)
	c.text(marginL+8, c.curY-11.5, title, "F2", 8.6, white)
	c.curY -= h
}

func toPDFASCII(s string) string {
	r := strings.NewReplacer(
		"\u2014", "--",
		"\u2013", "-",
		"\u2018", "'",
		"\u2019", "'",
		"\u201c", `"`,
		"\u201d", `"`,
		"\u2022", "*",
		"\u00a0", " ",
	)
	s = r.Replace(s)
	var b strings.Builder
	b.Grow(len(s))
	for _, ch := range s {
		if ch >= 32 && ch <= 126 {
			b.WriteRune(ch)
		} else {
			b.WriteByte('?')
		}
	}
	return b.String()
}

func pdfEscape(s string) string {
	a := toPDFASCII(s)
	return strings.NewReplacer(`\`, `\\`, `(`, `\(`, `)`, `\)`).Replace(a)
}

func wrapPDFLine(text string, maxChars, maxLines int) []string {
	rawParas := strings.Split(text, "\n")
	var lines []string
	truncated := false
	for _, para := range rawParas {
		rem := strings.TrimSpace(toPDFASCII(para))
		if rem == "" {
			continue
		}
		for rem != "" && len(lines) < maxLines {
			if len(rem) <= maxChars {
				lines = append(lines, rem)
				rem = ""
				break
			}
			splitAt := strings.LastIndexByte(rem[:maxChars+1], ' ')
			if splitAt < maxChars/3 {
				splitAt = maxChars
			}
			lines = append(lines, strings.TrimRight(rem[:splitAt], " "))
			rem = strings.TrimLeft(rem[splitAt:], " ")
		}
		if rem != "" {
			truncated = true
			break
		}
	}
	if len(lines) == 0 {
		return []string{"-"}
	}
	if truncated && maxLines > 0 {
		last := lines[len(lines)-1]
		cut := max(1, maxChars-3)
		if len(last) > cut {
			last = last[:cut]
		}
		lines[len(lines)-1] = strings.TrimRight(last, " ") + "..."
	}
	return lines
}

// RenderTechnicianOneSheetPDF generates a valid 2-page duplex US-Letter PDF 1.4 document
// with exact xref offsets and visual parity to create-autoinstall-usb.sh.
func RenderTechnicianOneSheetPDF(d OneSheetData) []byte {
	const (
		pageW    = 612.0
		pageH    = 792.0
		marginL  = 36.0
		contentW = 540.0
	)
	navy := pdfRGB{0.059, 0.153, 0.267}
	slate := pdfRGB{0.118, 0.227, 0.373}
	teal := pdfRGB{0.051, 0.580, 0.533}
	badgeDark := pdfRGB{0.200, 0.255, 0.333}
	amberBG := pdfRGB{0.996, 0.953, 0.780}
	amberBorder := pdfRGB{0.851, 0.467, 0.024}
	amberText := pdfRGB{0.573, 0.251, 0.055}
	redBG := pdfRGB{0.996, 0.929, 0.929}
	redBorder := pdfRGB{0.780, 0.145, 0.145}
	redText := pdfRGB{0.549, 0.090, 0.090}
	rowAlt := pdfRGB{0.969, 0.980, 0.988}
	white := pdfRGB{1.0, 1.0, 1.0}
	border := pdfRGB{0.796, 0.835, 0.882}
	textDark := pdfRGB{0.086, 0.125, 0.184}
	textMuted := pdfRGB{0.278, 0.333, 0.412}
	codeBG := pdfRGB{0.945, 0.961, 0.976}

	hostname := d.Hostname
	if hostname == "" {
		hostname = "oscar-host"
	}
	username := d.Username
	if username == "" {
		username = "oscaradmin"
	}
	profile := d.InstallProfile
	if profile == "" {
		profile = ProfileServer
	}
	opUser := d.OperatorUser
	if opUser == "" {
		opUser = "oscarop"
	}
	genUTC := d.GeneratedUTC
	if genUTC == "" {
		genUTC = time.Now().UTC().Format(time.RFC3339)
	}

	oscarVer := d.OscarVersion
	if oscarVer == "" {
		if d.BundlePath != "" {
			base := filepath.Base(d.BundlePath)
			if m := oscarVerFromBundleRe.FindStringSubmatch(base); len(m) == 2 {
				oscarVer = "v" + m[1]
			} else {
				oscarVer = base
			}
		} else {
			oscarVer = "OS-Only USB"
		}
	}

	profileDisplay := "Ubuntu Server (Headless -- Dedicated Portal)"
	if profile == ProfileDesktop {
		profileDisplay = "Ubuntu Desktop + Local Firefox (Standalone Workstation)"
	}

	linuxPWDisplay, linuxPWMono := "[Not provided; random per-USB password generated at USB write]", false
	if d.LinuxPasswordPlain != "" {
		linuxPWDisplay, linuxPWMono = d.LinuxPasswordPlain, true
	} else if d.LinuxPasswordHashedOnly {
		linuxPWDisplay, linuxPWMono = "[Pre-hashed SHA-512 supplied; plaintext unavailable]", false
	}

	opDisplay, opMono := fmt.Sprintf("User: %s  |  Pass: [Auto-generated 20-char at USB write]\nNon-sudo, non-docker local browser account", opUser), false
	if d.OperatorPasswordPlain != "" {
		opDisplay, opMono = fmt.Sprintf("User: %s  |  Pass: %s\nNon-sudo, non-docker local browser account", opUser, d.OperatorPasswordPlain), true
	} else if d.OperatorPasswordHashedOnly {
		opDisplay, opMono = fmt.Sprintf("User: %s  |  Pass: (pre-hashed)\nNon-sudo, non-docker local browser account", opUser), false
	}

	oscarWebDisplay, oscarWebMono := "User: admin   |   Pass: [Set 14+ char password during first-boot wizard]", false
	if d.OscarWebPasswordPlain != "" {
		oscarWebDisplay, oscarWebMono = fmt.Sprintf("User: admin   |   Pass: %s", d.OscarWebPasswordPlain), true
	} else if d.OscarWebPasswordHashedOnly {
		oscarWebDisplay, oscarWebMono = "User: admin   |   Pass: [Pre-encoded PBKDF2 hash supplied]", false
	}

	luksDisplay, luksMono := "Disabled (unencrypted 100% internal NVMe/SSD LVM)", false
	if d.LUKSPassphrase != "" {
		luksDisplay, luksMono = "ENABLED -- Passphrase: "+d.LUKSPassphrase, true
	}

	sshPolicy := "Password + SSH key login allowed"
	if d.SSHKeysOnly {
		sshPolicy = "SSH keys ONLY (password login disabled)"
	}
	sshDisplay := sshPolicy + " | No SSH public keys staged"
	if len(d.SSHKeys) > 0 {
		var labels []string
		for i, k := range d.SSHKeys {
			if i >= 4 {
				break
			}
			parts := strings.Fields(k)
			if len(parts) >= 3 {
				labels = append(labels, fmt.Sprintf("%s (%s)", parts[0], parts[2]))
			} else if len(parts) >= 1 {
				tail := parts[len(parts)-1]
				if len(tail) > 12 {
					tail = tail[len(tail)-12:]
				}
				labels = append(labels, fmt.Sprintf("%s (...%s)", parts[0], tail))
			}
		}
		if len(d.SSHKeys) > 4 {
			labels = append(labels, fmt.Sprintf("+%d more", len(d.SSHKeys)-4))
		}
		sshDisplay = fmt.Sprintf("%s | %d key(s): %s", sshPolicy, len(d.SSHKeys), strings.Join(labels, ", "))
	}

	isoDisplay := "Not specified"
	if d.ISOPath != "" {
		isoDisplay = fmt.Sprintf("%s (%s)", filepath.Base(d.ISOPath), formatPathSize(d.ISOPath))
	}
	bundleDisplay := "None (OS-only Ubuntu autoinstall USB)"
	if d.BundlePath != "" {
		bundleDisplay = fmt.Sprintf("%s (%s) -> /srv/oscar/", filepath.Base(d.BundlePath), formatPathSize(d.BundlePath))
	}
	shaDisplay := "N/A (no offline bundle)"
	if d.BundleSHA256 != "" {
		shaDisplay = d.BundleSHA256
	} else if d.BundlePath != "" {
		shaDisplay = "Verified during USB write"
	}
	lanesDisplay := "None pre-staged (configure in OSCAR UI or wizard)"
	if d.LanesFile != "" {
		lanesDisplay = fmt.Sprintf("%s -> /srv/oscar/seed/%s", filepath.Base(d.LanesFile), filepath.Base(d.LanesFile))
	}
	var seeds []string
	for _, sf := range d.SeedFiles {
		if sf != "" {
			seeds = append(seeds, filepath.Base(sf))
		}
	}
	if d.OscarWebPasswordPlain != "" || d.OscarWebPasswordHashedOnly {
		seeds = append(seeds, "oscar-admin-password.txt (PBKDF2 hash)")
	}
	if d.AutoInitOscar {
		seeds = append(seeds, "auto-provision.env")
	}
	seedsDisplay := "None"
	if len(seeds) > 0 {
		seedsDisplay = strings.Join(seeds, ", ")
	}
	manualsDisplay := "Included inside offline bundle (/srv/oscar/)"
	if len(d.BundledManuals) > 0 {
		manualsDisplay = strings.Join(d.BundledManuals, ", ")
	}
	modeDisplay := "Interactive First-Boot Wizard (auto-opens on login, or: sudo oscar-wizard)"
	if d.AutoInitOscar {
		modeDisplay = "Turnkey Unattended Auto-Init (oscar-autoprovision.service)"
	}
	sudoDisplay := "Passwordless sudo (NOPASSWD enabled)"
	if d.RequireSudoPassword {
		sudoDisplay = "Password required for sudo"
	}
	netDisplay, netMono := "Non-blocking DHCP (configure static IP in First-Boot Wizard)", false
	if d.StaticNetworkSummary != "" {
		netDisplay, netMono = d.StaticNetworkSummary, true
	}
	bkDisplay, bkMono := "Not pre-staged (configure during USB backup setup)", false
	if d.BackupKeySummary != "" {
		bkDisplay, bkMono = d.BackupKeySummary, true
	}
	targetDesc := d.TargetDesc
	if targetDesc == "" {
		targetDesc = "Removable USB Drive"
	}

	// -------- PAGE 1 --------
	p1 := &pdfCanvas{curY: 758.0}
	const headerH = 48.0
	p1.rect(marginL, p1.curY-headerH, contentW, headerH, &navy, nil, 0.6)
	p1.text(marginL+12, p1.curY-19, "OSCAR BARE-METAL DEPLOYMENT -- TECHNICIAN ONE-SHEET", "F2", 12.5, white)
	subLine := fmt.Sprintf("Target Host: %s   |   OSCAR: %s   |   Generated: %s", hostname, oscarVer, genUTC)
	if len(subLine) > 95 {
		subLine = subLine[:95]
	}
	p1.text(marginL+12, p1.curY-36, subLine, "F1", 8.5, pdfRGB{0.82, 0.87, 0.93})

	badgeTxt, badgeW, badgeFill, badgePadX := "INTERACTIVE WIZARD", 106.0, badgeDark, 9.0
	if d.AutoInitOscar {
		badgeTxt, badgeW, badgeFill, badgePadX = "TURNKEY AUTO-INIT", 100.0, teal, 11.0
	}
	badgeX := marginL + contentW - badgeW - 10
	p1.rect(badgeX, p1.curY-33, badgeW, 19, &badgeFill, nil, 0.6)
	p1.text(badgeX+badgePadX, p1.curY-26.5, badgeTxt, "F2", 7.8, white)
	p1.curY -= headerH + 6

	const warnH = 24.0
	p1.rect(marginL, p1.curY-warnH, contentW, warnH, &amberBG, &amberBorder, 0.9)
	p1.text(marginL+8, p1.curY-10.5, "SENSITIVE CREDENTIALS -- PRINT FOR SITE SECURITY BINDER & HANDOVER (LOCAL WORKSTATION COPY ONLY)", "F2", 7.6, amberText)
	p1.text(marginL+8, p1.curY-20.0, "This one-sheet is NEVER written to the USB drive. Print now for field setup, then securely delete this PDF after site handover.", "F1", 7.4, amberText)
	p1.curY -= warnH + 7

	type kvRow struct {
		label    string
		value    string
		mono     bool
		maxLines int
	}
	drawKV := func(rows []kvRow) {
		const labelW = 142.0
		valX := marginL + labelW + 6.0
		topY := p1.curY
		compact := profile == ProfileDesktop
		rowPad, lineH, minH := 4.5, 10.2, 14.5
		if compact {
			rowPad, lineH, minH = 3.5, 9.4, 13.5
		}
		for idx, r := range rows {
			font, fontSize, maxChars := "F1", 8.2, 82
			if compact {
				fontSize = 8.0
			}
			if r.mono {
				font, maxChars = "F4", 66
				if compact {
					fontSize = 7.9
				} else {
					fontSize = 8.1
				}
			}
			wrapped := wrapPDFLine(r.value, maxChars, r.maxLines)
			rowH := max(minH, rowPad+float64(len(wrapped))*lineH)
			bg := white
			if idx%2 == 1 {
				bg = rowAlt
			}
			p1.rect(marginL, p1.curY-rowH, contentW, rowH, &bg, nil, 0.6)
			p1.line(marginL, p1.curY-rowH, marginL+contentW, p1.curY-rowH, border, 0.45)
			lblSize := 8.0
			if compact {
				lblSize = 7.9
			}
			p1.text(marginL+7, p1.curY-9.8, r.label, "F2", lblSize, textMuted)
			ly := p1.curY - 9.8
			for _, wl := range wrapped {
				p1.text(valX, ly, wl, font, fontSize, textDark)
				ly -= lineH
			}
			p1.curY -= rowH
		}
		p1.line(marginL+labelW, topY, marginL+labelW, p1.curY, border, 0.5)
		p1.rect(marginL, p1.curY, contentW, topY-p1.curY, nil, &border, 0.6)
		if compact {
			p1.curY -= 5
		} else {
			p1.curY -= 7
		}
	}

	p1.sectionHeader(marginL, contentW, "1. SYSTEM IDENTITY, PASSWORDS & PASSPHRASES", slate, white)
	sec1 := []kvRow{
		{"Install Profile", profileDisplay, false, 1},
		{"Target Hostname / URLs", fmt.Sprintf("%s  |  https://%s/  |  /admin/", hostname, hostname), true, 2},
		{"Linux Admin Username", fmt.Sprintf("%s   (SSH: ssh %s@%s)", username, username, hostname), true, 1},
		{"Linux Admin Password", linuxPWDisplay, linuxPWMono, 2},
	}
	if profile == ProfileDesktop {
		sec1 = append(sec1, kvRow{"Local Operator Desktop", opDisplay, opMono, 2})
	}
	sec1 = append(sec1,
		kvRow{"Sudo Privilege Policy", sudoDisplay, false, 1},
		kvRow{"LUKS2 Disk Encryption", luksDisplay, luksMono, 2},
		kvRow{"SSH Access & Keys", sshDisplay, false, 2},
		kvRow{"OSCAR Web Admin Login", oscarWebDisplay, oscarWebMono, 2},
		kvRow{"Backup Encryption Key", bkDisplay, bkMono, 2},
		kvRow{"Staged Site Network", netDisplay, netMono, 2},
	)
	drawKV(sec1)

	p1.sectionHeader(marginL, contentW, "2. INSTALLATION MEDIA, VERIFIED CHECKSUMS & PRE-STAGED FILES", slate, white)
	isoLabel := "Ubuntu Live Server ISO"
	if profile == ProfileDesktop {
		isoLabel = "Ubuntu Desktop Live ISO"
	}
	drawKV([]kvRow{
		{"Target USB / Image", targetDesc, false, 1},
		{isoLabel, isoDisplay, false, 1},
		{"OSCAR Offline Bundle", bundleDisplay, false, 2},
		{"Verified Bundle SHA-256", shaDisplay, true, 2},
		{"Pre-Staged Lanes/Config", lanesDisplay, false, 2},
		{"Staged Seed Files", seedsDisplay, false, 2},
		{"Bundled Manuals / Docs", manualsDisplay, false, 2},
		{"First-Boot Mode", modeDisplay, false, 1},
	})

	p1.sectionHeader(marginL, contentW, "3. POST-AUTOINSTALL FIELD SETUP & ACCESS CHECKLIST", slate, white)
	var step4 string
	if d.AutoInitOscar {
		step4 = fmt.Sprintf("4. Verify Turnkey OSCAR: Run 'sudo bash /srv/oscar/oscar-*/oscar.sh status' (log: /var/log/oscar-autoprovision.log). Open https://%s/ as 'admin', register site users/Passkeys, and upload .pmtiles or site diagram if not pre-staged.", hostname)
	} else if profile == ProfileDesktop {
		step4 = fmt.Sprintf("4. Run First-Boot Wizard: Sign in as '%s' and launch 'OSCAR-First-Boot-Setup' on Desktop (or run 'sudo oscar-wizard') to install Docker/SSH offline and initialize OSCAR. Operators then sign in as '%s' and open 'OSCAR Console'.", username, opUser)
	} else {
		step4 = "4. Run First-Boot Wizard: The OSCAR Provisioning Wizard auto-launches on first login (or run 'sudo oscar-wizard') to optimize host offline, apply static IP, restore a backup, or initialize OSCAR."
	}
	luksHint := ""
	if d.LUKSPassphrase != "" {
		luksHint = "Enter the LUKS2 Boot Passphrase above when prompted. "
	}
	profKind := "Server"
	opHint := " on console or SSH"
	if profile == ProfileDesktop {
		profKind = "Desktop Minimal + Local Firefox"
		opHint = fmt.Sprintf(" (daily operators sign in as '%s')", opUser)
	}
	checklist := []string{
		"1. Boot Target Machine: Insert this USB into the target x86-64 machine (no internet needed), select USB in UEFI Boot Menu, then choose 'INSTALL OSCAR (ERASES Internal NVMe/SSD)' -> 'CONFIRM: ERASE Internal NVMe/SSD & Install OSCAR'.",
		fmt.Sprintf("2. Complete Unattended Install: Ubuntu (%s) installs onto the internal NVMe/SSD (100%% LVM; USB drives protected) and stages OSCAR into /srv/oscar/ (verified & unpacked on first boot). Remove USB when prompted and press Enter.", profKind),
		fmt.Sprintf("3. Unlock & Sign In: %sLog in as admin '%s'%s.", luksHint, username, opHint),
		step4,
		"5. Hardware & Ops Check: Verify Admin Console (/admin/), time sync, and lanes. Power 1-4 TB M.2 NVMe USB backup drives via a mains-powered USB 3.2 Gen 2 hub or 15W USB-C port (USB-NVMe quirks pre-installed).",
		"6. Handover & Cleanup: Record the assigned site IP below, file this printed one-sheet in the site binder, and securely delete the local PDF copy from the staging workstation.",
	}
	panelTop := p1.curY
	wrappedSteps := make([][]string, len(checklist))
	totalStepLines := 0
	for i, s := range checklist {
		wrappedSteps[i] = wrapPDFLine(s, 124, 3)
		totalStepLines += len(wrappedSteps[i])
	}
	const quickCmdH = 26.0
	lineStep, stepGap := 9.5, 2.5
	panelH := 8.0 + float64(totalStepLines)*lineStep + float64(len(wrappedSteps))*stepGap + quickCmdH + 6.0
	if panelTop-panelH < 94.0 {
		lineStep, stepGap = 8.6, 1.6
		panelH = 6.0 + float64(totalStepLines)*lineStep + float64(len(wrappedSteps))*stepGap + quickCmdH + 5.0
	}
	p1.rect(marginL, panelTop-panelH, contentW, panelH, &white, &border, 0.6)
	cy := panelTop - 11.5
	for _, ws := range wrappedSteps {
		p1.rect(marginL+8, cy-1.0, 6.5, 6.5, &white, &slate, 0.6)
		for _, sl := range ws {
			p1.text(marginL+19, cy, sl, "F1", 7.8, textDark)
			cy -= lineStep
		}
		cy -= stepGap
	}
	cmdBoxY := panelTop - panelH + 4.5
	p1.rect(marginL+6, cmdBoxY, contentW-12, quickCmdH, &codeBG, &border, 0.5)
	p1.text(marginL+12, cmdBoxY+15.5, "Commands:  sudo bash /srv/oscar/oscar-*/oscar.sh status   |   sudo oscar-wizard   |   oscar.sh reset-admin-password", "F3", 7.3, navy)
	p1.text(marginL+12, cmdBoxY+5.5, "Paths:     Release: /srv/oscar/   |   Seeds: /srv/oscar/seed/   |   Auto-Init Log: /var/log/oscar-autoprovision.log", "F3", 7.3, navy)

	signTop := min(panelTop-panelH-6.0, 86.0)
	const signH = 44.0
	signY := max(38.0, signTop-signH)
	p1.rect(marginL, signY, contentW, signH, &rowAlt, &border, 0.6)
	p1.text(marginL+8, signY+33.5, "FIELD DEPLOYMENT SIGN-OFF", "F2", 7.8, slate)
	p1.text(marginL+8, signY+20.5, "Site / Facility: _____________________________________   Assigned IP: _________________________   Date: __________________", "F1", 8.0, textDark)
	p1.text(marginL+8, signY+7.5, "Technician: __________________________________________   Signature: ___________________________   Binder Ref: ____________", "F1", 8.0, textDark)
	p1.text(marginL, 24.0, fmt.Sprintf("OSCAR Bare-Metal Autoinstall USB Creator   |   Host: %s   |   Page 1 of 2 (Turn over for BIOS Checklist & Troubleshooting)   |   Local copy only", hostname), "F1", 7.0, textMuted)

	// -------- PAGE 2 (Back Side -- Duplex) --------
	p2 := &pdfCanvas{curY: 758.0}
	const p2HeaderH = 44.0
	p2.rect(marginL, p2.curY-p2HeaderH, contentW, p2HeaderH, &navy, nil, 0.6)
	p2.text(marginL+12, p2.curY-18, "OSCAR FIELD REFERENCE -- PRE-BOOT BIOS CHECKLIST & QUICK TROUBLESHOOTING", "F2", 11.5, white)
	p2Sub := fmt.Sprintf("Target Host: %s   |   OSCAR: %s   |   Page 2 of 2 (Back Side -- Site Binder)", hostname, oscarVer)
	if len(p2Sub) > 115 {
		p2Sub = p2Sub[:115]
	}
	p2.text(marginL+12, p2.curY-34, p2Sub, "F1", 8.4, pdfRGB{0.82, 0.87, 0.93})
	p2.curY -= p2HeaderH + 7.0

	const redH = 44.0
	p2.rect(marginL, p2.curY-redH, contentW, redH, &redBG, &redBorder, 1.0)
	p2.text(marginL+8, p2.curY-11.5, "DO NOT CHANGE THESE BIOS / UEFI SETTINGS (RISK OF MAKING COMPUTER UNBOOTABLE)", "F2", 8.0, redText)
	p2.text(marginL+8, p2.curY-22.5, "1) NEVER switch Boot Mode from UEFI to Legacy / CSM.   2) NEVER clear Secure Boot Platform Keys (PK) or enter Custom Key Mode.", "F1", 7.5, redText)
	p2.text(marginL+8, p2.curY-33.0, "3) NEVER clear TPM keys while Windows BitLocker is active without a recovery key.   4) NEVER change CPU voltage or RAM overclocking.", "F1", 7.5, redText)
	p2.curY -= redH + 8.0

	p2.sectionHeader(marginL, contentW, "4. PRE-BOOT BIOS / UEFI CHECKLIST (SAFE & REVERSIBLE SETTINGS ONLY)", slate, white)
	biosSteps := []string{
		"UEFI Secure Boot -- Keep ENABLED: Ubuntu 26.04 / 24.04 LTS uses a Microsoft-signed UEFI shim; do not disable Secure Boot.",
		"USB Boot & One-Time Boot Menu -- Enable USB Boot if disabled, then press the vendor Boot Menu key at power-on (Dell/Lenovo: F12, HP: F9, ASUS: F8/Esc, Supermicro/Intel: F11) and choose UEFI: <USB Drive>.",
		"Storage Controller (ONLY if Ubuntu reports 'No disk found') -- Some Dell/HP/ASUS PCs ship set to Intel VMD or RAID On, hiding the NVMe SSD from Linux. Switch strictly to AHCI / NVMe (reversible), save, and reboot USB.",
		"Windows Fast Startup & Existing BitLocker -- Fully shut down Windows (Shift + Shut Down) before booting USB. Existing BitLocker on an old Windows drive does not block a fresh OSCAR wipe-and-install once the SSD is visible.",
		"Wired Ethernet for Air-Gapped Installs -- Connect wired Gigabit Ethernet (inbox Linux drivers). Avoid exotic Wi-Fi 7 or unverified USB-Ethernet dongles during air-gapped provisioning.",
		"Unplug Extra External Drives -- Disconnect backup or data USB drives before booting the installer USB so only the internal target NVMe/SSD and installer USB are attached.",
	}
	biosWrapped := make([][]string, len(biosSteps))
	biosLines := 0
	for i, s := range biosSteps {
		biosWrapped[i] = wrapPDFLine(s, 120, 3)
		biosLines += len(biosWrapped[i])
	}
	biosPanelH := 10.0 + float64(biosLines)*9.4 + float64(len(biosWrapped))*3.0 + 4.0
	p2.rect(marginL, p2.curY-biosPanelH, contentW, biosPanelH, &white, &border, 0.6)
	by := p2.curY - 12.0
	for _, ws := range biosWrapped {
		p2.rect(marginL+8, by-1.0, 6.2, 6.2, &white, &slate, 0.6)
		for _, sl := range ws {
			p2.text(marginL+19, by, sl, "F1", 7.8, textDark)
			by -= 9.4
		}
		by -= 3.0
	}
	p2.curY -= biosPanelH + 9.0

	p2.sectionHeader(marginL, contentW, "5. FIELD INSTALL, NETWORK/TLS, CAMERA & DETECTOR QUICK TROUBLESHOOTING", slate, white)
	tRows := [][2]string{
		{"Installer reports 'No disk found'", "Enter BIOS -> Storage Controller -> change Intel VMD / RAID On to AHCI / NVMe (keep UEFI + Secure Boot ON), save, and reboot USB."},
		{"USB copy warning / slow USB stick", "Fail-soft staging still completes Ubuntu OS. After reboot, re-insert USB, sign in as admin, run 'sudo oscar-wizard', and check /var/log/oscar-media-stage.log."},
		{"Browser TLS warning (:443 / :8444)", "Desktop: open OSCAR Console in Firefox (auto-trusts tls/local-ca.crt). Chrome or other LAN PCs: open /health?tab=infrastructure -> Download Local Root CA and import once."},
		{"Server LAN IP changed (DHCP / move)", "If UI is reachable: /health?tab=infrastructure -> TLS Certificate -> enter new IP SAN -> Refresh TLS (~3s). To change the host OS NIC IP itself: sudo bash oscar.sh apply-site-network."},
		{"Camera blank / 'Preparing live video'", "OSCAR requires H.264 (codec_name=h264). If a camera defaults to H.265/HEVC, switch Primary Stream (and optional Substream) to H.264, 15 fps, 1-2s keyframe interval in camera UI."},
		{"RS-350 / Aspect / Phone offline", "Confirm static IP & port reachability from the server (Rapiscan :1600, Aspect Modbus :502, RS-350 TCP/HTTP, OSCAR-MIKE mobile-ingest account) and inspect /admin/ + /health."},
		{"USB NVMe backup drive disconnects", "Power 1-4 TB M.2 NVMe enclosures through a mains-powered USB 3.2 Gen 2 hub or 15W USB-C port (avoid unpowered front USB 2.0). Verify under /usb-backups."},
		{"Windows WSL 2 disk / Support Bundle", "On Windows 11, reclaim WSL 2 space in-browser via /health?tab=infrastructure -> Compact WSL 2 VHDX (type COMPACT). Export a redacted Support Bundle anytime from Help (?) or /health."},
	}
	const tLabelW = 152.0
	tValX := marginL + tLabelW + 6.0
	tTopY := p2.curY
	for idx, row := range tRows {
		symLines := wrapPDFLine(row[0], 29, 2)
		fixLines := wrapPDFLine(row[1], 84, 3)
		nLines := max(len(symLines), len(fixLines))
		rowH := max(16.0, 6.0+float64(nLines)*9.3)
		bg := white
		if idx%2 == 1 {
			bg = rowAlt
		}
		p2.rect(marginL, p2.curY-rowH, contentW, rowH, &bg, nil, 0.6)
		p2.line(marginL, p2.curY-rowH, marginL+contentW, p2.curY-rowH, border, 0.45)
		sy := p2.curY - 10.0
		for _, sl := range symLines {
			p2.text(marginL+7, sy, sl, "F2", 7.6, textMuted)
			sy -= 9.3
		}
		fy := p2.curY - 10.0
		for _, fl := range fixLines {
			p2.text(tValX, fy, fl, "F1", 7.8, textDark)
			fy -= 9.3
		}
		p2.curY -= rowH
	}
	p2.line(marginL+tLabelW, tTopY, marginL+tLabelW, p2.curY, border, 0.5)
	p2.rect(marginL, p2.curY, contentW, tTopY-p2.curY, nil, &border, 0.6)
	p2.curY -= 10.0

	p2.sectionHeader(marginL, contentW, "6. FIELD DIAGNOSTIC & RECOVERY COMMAND REFERENCE (RUN ON HOST CONSOLE / SSH)", slate, white)
	const diagBoxH = 66.0
	p2.rect(marginL, p2.curY-diagBoxH, contentW, diagBoxH, &codeBG, &border, 0.6)
	p2.text(marginL+10, p2.curY-12.5, "Host & Stack Check:  sudo bash /srv/oscar/oscar-*/oscar.sh host-check   |   sudo bash /srv/oscar/oscar-*/oscar.sh status", "F3", 7.2, navy)
	p2.text(marginL+10, p2.curY-24.0, "Network & TLS:       sudo bash /srv/oscar/oscar-*/oscar.sh apply-site-network   |   oscar.sh refresh-tls --tls-san <IP>", "F3", 7.2, navy)
	p2.text(marginL+10, p2.curY-35.5, "Camera Codec Check:  ffprobe -v error -select_streams v:0 -show_entries stream=codec_name,width,height rtsp://<CAM_IP>/...", "F3", 7.2, navy)
	p2.text(marginL+10, p2.curY-47.0, "Install Logs:        /var/log/oscar-media-stage.log   |   /var/log/oscar-autoprovision.log   |   sudo oscar-wizard", "F3", 7.2, navy)
	p2.text(marginL+10, p2.curY-58.5, "Support Bundle:      sudo bash /srv/oscar/oscar-*/oscar.sh support-bundle   (or Help (?) / /health in browser)", "F3", 7.2, navy)
	p2.text(marginL, 24.0, fmt.Sprintf("OSCAR Bare-Metal Autoinstall USB Creator   |   Host: %s   |   Page 2 of 2 (Back: BIOS & Troubleshooting)   |   In-App Help (?) & docs/TROUBLESHOOTING_GUIDE.md", hostname), "F1", 7.0, textMuted)

	p1Stream := []byte(strings.Join(p1.cmds, "\n") + "\n")
	p2Stream := []byte(strings.Join(p2.cmds, "\n") + "\n")

	// Assemble valid 2-page PDF 1.4 with exact xref offsets
	objects := [][]byte{
		[]byte("<< /Type /Catalog /Pages 2 0 R >>"),
		[]byte("<< /Type /Pages /Kids [3 0 R 9 0 R] /Count 2 >>"),
		[]byte(fmt.Sprintf("<< /Type /Page /Parent 2 0 R /MediaBox [0 0 %.0f %.0f] /Resources << /Font << /F1 4 0 R /F2 5 0 R /F3 6 0 R /F4 7 0 R >> >> /Contents 8 0 R >>", pageW, pageH)),
		[]byte("<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica /Encoding /WinAnsiEncoding >>"),
		[]byte("<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica-Bold /Encoding /WinAnsiEncoding >>"),
		[]byte("<< /Type /Font /Subtype /Type1 /BaseFont /Courier /Encoding /WinAnsiEncoding >>"),
		[]byte("<< /Type /Font /Subtype /Type1 /BaseFont /Courier-Bold /Encoding /WinAnsiEncoding >>"),
		append(append([]byte(fmt.Sprintf("<< /Length %d >>\nstream\n", len(p1Stream))), p1Stream...), []byte("endstream")...),
		[]byte(fmt.Sprintf("<< /Type /Page /Parent 2 0 R /MediaBox [0 0 %.0f %.0f] /Resources << /Font << /F1 4 0 R /F2 5 0 R /F3 6 0 R /F4 7 0 R >> >> /Contents 10 0 R >>", pageW, pageH)),
		append(append([]byte(fmt.Sprintf("<< /Length %d >>\nstream\n", len(p2Stream))), p2Stream...), []byte("endstream")...),
	}

	var out bytes.Buffer
	out.Write([]byte("%PDF-1.4\n%\xe2\xe3\xcf\xd3\n"))
	offsets := make([]int, len(objects)+1)
	for i, obj := range objects {
		offsets[i+1] = out.Len()
		fmt.Fprintf(&out, "%d 0 obj\n", i+1)
		out.Write(obj)
		out.WriteString("\nendobj\n")
	}
	xrefPos := out.Len()
	fmt.Fprintf(&out, "xref\n0 %d\n", len(objects)+1)
	out.WriteString("0000000000 65535 f \n")
	for i := 1; i <= len(objects); i++ {
		fmt.Fprintf(&out, "%010d 00000 n \n", offsets[i])
	}
	fmt.Fprintf(&out, "trailer\n<< /Size %d /Root 1 0 R >>\nstartxref\n%d\n%%%%EOF\n", len(objects)+1, xrefPos)
	return out.Bytes()
}

// WriteTechnicianOneSheetPDF atomically writes the 2-page Technician Handover One-Sheet PDF
// strictly with 0600 permissions onto the local workstation (never to the USB drive).
func WriteTechnicianOneSheetPDF(destPath string, data OneSheetData) error {
	pdfBytes := RenderTechnicianOneSheetPDF(data)
	return writeFileAtomic(destPath, pdfBytes, 0o600)
}

func formatPathSize(p string) string {
	fi, err := os.Stat(p)
	if err != nil {
		return "n/a"
	}
	sz := float64(fi.Size())
	const (
		kib = 1024.0
		mib = 1024.0 * kib
		gib = 1024.0 * mib
	)
	switch {
	case sz >= gib:
		return fmt.Sprintf("%.2f GiB", sz/gib)
	case sz >= mib:
		return fmt.Sprintf("%.1f MiB", sz/mib)
	case sz >= kib:
		return fmt.Sprintf("%.1f KiB", sz/kib)
	default:
		return fmt.Sprintf("%d B", fi.Size())
	}
}
