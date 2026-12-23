package imager

import (
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"regexp"
	"strings"

	"github.com/ORNL/oscar/oscar-ctl/pkg/crypto"
)

var (
	reLocaleLine    = regexp.MustCompile(`(?m)^(\s*locale:\s*).*$`)
	reTimezoneLine  = regexp.MustCompile(`(?m)^(\s*timezone:\s*).*$`)
	reKeyboardLine  = regexp.MustCompile(`(?m)^(\s*layout:\s*).*$`)
	reHostnameLine  = regexp.MustCompile(`(?m)^(\s*hostname:\s*).*$`)
	reUsernameLine  = regexp.MustCompile(`(?m)^(\s*username:\s*).*$`)
	rePasswordLine  = regexp.MustCompile(`(?m)^(\s*password:\s*).*$`)
	reAuthKeysEmpty = regexp.MustCompile(`(?m)^\s*authorized-keys:\s*\[\]\s*$`)
	reAllowPWLine   = regexp.MustCompile(`(?m)^(\s*allow-pw:\s*).*$`)
	reSudoNopasswd  = regexp.MustCompile(`(?m)^\s*-\s*curtin in-target --target=/target -- sh -c 'echo "oscaradmin ALL=\(ALL\) NOPASSWD:ALL".*$\n?`)
	reSourceServer  = regexp.MustCompile(`(?m)^(\s*id:\s*)ubuntu-server(\s*)$`)
	reNetworkV2     = regexp.MustCompile(`(?m)(^  network:\n    version: 2\n)`)
	reSSHInstallSrv = regexp.MustCompile(`(?m)^(\s*install-server:\s*)true(\s*)$`)

	reGrubTimeout   = regexp.MustCompile(`(?m)^(\s*set\s+timeout=)30(\s*)$`)
	reGrubKernel    = regexp.MustCompile(`(?m)^(\s*linux(?:efi)?\s+/casper/(?:hwe-)?vmlinuz\b[^\n]*?)\s+(---[^\n]*)$`)
	reGrubMenuEntry = regexp.MustCompile(`(?s)menuentry\s+["']([^"']+)["']\s*\{([^}]*)\}`)
	reHasAutoInst   = regexp.MustCompile(`(?:^|\s)autoinstall(?:\s|$)`)
)

const (
	grubPatchedSafeMarker       = "# OSCAR_GRUB_PATCHED_V2 mode=safe"
	grubPatchedUnattendedMarker = "# OSCAR_GRUB_PATCHED_V2 mode=unattended"
)

const grubAutoinstallInject = "autoinstall ds=nocloud " +
	"usb-storage.quirks=0bda:9210:u,152d:0583:u,174c:2362:u,152d:0562:u,152d:0578:u " +
	"usbcore.quirks=0bda:9210:k,152d:0583:k,174c:2362:k,152d:0562:k,152d:0578:k"

var localeMap = map[string]string{
	"en": "en_US.UTF-8", "es": "es_ES.UTF-8", "fr": "fr_FR.UTF-8", "el": "el_GR.UTF-8",
	"zh": "zh_CN.UTF-8", "hi": "hi_IN.UTF-8", "ar": "ar_EG.UTF-8", "bn": "bn_BD.UTF-8",
	"pt": "pt_BR.UTF-8", "ru": "ru_RU.UTF-8", "ur": "ur_PK.UTF-8",
}

// RenderUserData renders the declarative cloud-init autoinstall user-data YAML from templateText
// with 100% parity to create-autoinstall-usb.sh:render_custom_user_data (preserving fail-soft
// standalone CIDATA staging via stage-oscar.sh, zero inline PYZ heredocs).
func RenderUserData(templateText string, spec USBSpec) (string, error) {
	profile := spec.Profile
	if profile == "" {
		profile = ProfileServer
	}
	if profile != ProfileServer && profile != ProfileDesktop {
		return "", fmt.Errorf("unsupported install profile %q", profile)
	}

	hostname := strings.TrimSpace(spec.Hostname)
	if hostname == "" {
		hostname = "oscar-host"
	}
	if !ValidHostname(hostname) {
		return "", fmt.Errorf("invalid hostname %q", hostname)
	}

	username := strings.TrimSpace(spec.Username)
	if username == "" {
		username = "oscaradmin"
	}
	if !ValidLinuxUsername(username) || username == "root" {
		return "", fmt.Errorf("invalid Linux admin username %q", username)
	}

	targetLang := strings.ToLower(strings.TrimSpace(spec.TargetLanguage))
	if targetLang == "" {
		targetLang = "en"
	}
	targetLocale, ok := localeMap[targetLang]
	if !ok {
		targetLocale = "en_US.UTF-8"
	}
	keyboard := strings.TrimSpace(spec.KeyboardLayout)
	if keyboard == "" {
		keyboard = "us"
	}
	tz := strings.TrimSpace(spec.Timezone)
	if tz == "" {
		tz = "UTC"
	}

	var cleanSSHKeys []string
	for _, k := range spec.SSHKeys {
		k = strings.TrimSpace(k)
		if k == "" {
			continue
		}
		for _, r := range k {
			if r < 32 || r == 127 {
				return "", errors.New("rejected SSH public key containing control characters")
			}
		}
		cleanSSHKeys = append(cleanSSHKeys, k)
	}
	if spec.SSHKeysOnly && len(cleanSSHKeys) == 0 {
		return "", errors.New("--ssh-keys-only requires at least one SSH public key")
	}

	text := strings.ReplaceAll(templateText, "\r\n", "\n")

	text = replaceFirstSubmatch(reLocaleLine, text, targetLocale)
	text = replaceFirstSubmatch(reTimezoneLine, text, tz)
	text = replaceFirstSubmatch(reKeyboardLine, text, keyboard)
	text = replaceFirstSubmatch(reHostnameLine, text, hostname)
	text = replaceFirstSubmatch(reUsernameLine, text, username)

	if spec.PasswordHash != "" {
		if !crypto.ValidSHA512CryptHash(spec.PasswordHash) {
			return "", errors.New("invalid SHA-512 ($6$) password hash")
		}
		quotedHash, _ := json.Marshal(spec.PasswordHash)
		text = replaceFirstSubmatch(rePasswordLine, text, string(quotedHash))
	}

	if len(cleanSSHKeys) > 0 {
		var sb strings.Builder
		sb.WriteString("    authorized-keys:")
		for _, k := range cleanSSHKeys {
			qk, _ := json.Marshal(k)
			sb.WriteString("\n      - ")
			sb.Write(qk)
		}
		text = replaceFirstLiteral(reAuthKeysEmpty, text, sb.String())
	}

	if spec.SSHKeysOnly {
		text = replaceFirstSubmatch(reAllowPWLine, text, "false")
		text = strings.Replace(
			text,
			`PermitRootLogin no\nX11Forwarding no\nMaxAuthTries 4\n`,
			`PermitRootLogin no\nPasswordAuthentication no\nKbdInteractiveAuthentication no\nX11Forwarding no\nMaxAuthTries 4\n`,
			1,
		)
	}

	if spec.LUKSPassphrase != "" {
		luksJSON, _ := json.Marshal(spec.LUKSPassphrase)
		luksStr := string(luksJSON)
		text = strings.Replace(
			text,
			"\"sizing-policy\": \"all\",\n          \"match\": {\"path\": target_disk},",
			fmt.Sprintf("\"sizing-policy\": \"all\",\n          \"password\": %s,\n          \"match\": {\"path\": target_disk},", luksStr),
			1,
		)
		text = strings.Replace(
			text,
			"    layout:\n      name: lvm\n      sizing-policy: all",
			fmt.Sprintf("    layout:\n      name: lvm\n      sizing-policy: all\n      password: %s", luksStr),
			1,
		)
	}

	if spec.RequireSudoPassword {
		text = replaceFirstLiteral(reSudoNopasswd, text, "")
	} else if username != "oscaradmin" {
		text = strings.ReplaceAll(text, "oscaradmin ALL=(ALL) NOPASSWD:ALL", username+" ALL=(ALL) NOPASSWD:ALL")
		text = strings.ReplaceAll(text, "90-oscaradmin", "90-"+username)
	}

	if username != "oscaradmin" {
		text = strings.ReplaceAll(text, `stage-oscar.sh" "oscaradmin"`, fmt.Sprintf(`stage-oscar.sh" "%s"`, username))
	}

	if profile == ProfileDesktop {
		opUser := strings.TrimSpace(spec.OperatorUser)
		if opUser == "" {
			opUser = "oscarop"
		}
		if !ValidLinuxUsername(opUser) || opUser == "root" || opUser == username {
			return "", fmt.Errorf("invalid desktop operator username %q", opUser)
		}
		if !crypto.ValidSHA512CryptHash(spec.OperatorPasswordHash) {
			return "", errors.New("desktop profile requires a valid SHA-512 ($6$) operator password hash")
		}

		var replaced bool
		text, replaced = replaceFirstStrict(reSourceServer, text, "${1}ubuntu-desktop-minimal${2}")
		if !replaced {
			return "", errors.New("failed to replace source.id with ubuntu-desktop-minimal")
		}
		text, replaced = replaceFirstStrict(reNetworkV2, text, "${1}    renderer: NetworkManager\n")
		if !replaced {
			return "", errors.New("failed to insert network.renderer: NetworkManager")
		}
		text, replaced = replaceFirstStrict(reSSHInstallSrv, text, "${1}false${2}")
		if !replaced {
			return "", errors.New("failed to set ssh.install-server: false for desktop profile")
		}

		desktopYAML, err := buildDesktopLateCommandYAML(hostname, username, opUser, spec.OperatorPasswordHash, targetLang, cleanSSHKeys)
		if err != nil {
			return "", err
		}
		if !strings.HasSuffix(text, "\n") {
			text += "\n"
		}
		text += desktopYAML
	}

	return text, nil
}

func buildDesktopLateCommandYAML(hostname, username, operatorUser, operatorPassHash, targetLang string, sshKeys []string) (string, error) {
	policies := map[string]any{
		"OverrideFirstRunPage":   "",
		"DontCheckDefaultBrowser": true,
		"DisableTelemetry":       true,
		"Certificates": map[string]any{
			"ImportEnterpriseRoots": true,
		},
		"ManagedBookmarks": []map[string]string{
			{"toplevel_name": "OSCAR"},
			{"name": "OSCAR Console", "url": fmt.Sprintf("https://%s/", hostname)},
			{"name": "OSCAR Admin", "url": fmt.Sprintf("https://%s/admin/", hostname)},
		},
	}
	if targetLang != "" && targetLang != "en" {
		policies["RequestedLocales"] = []string{targetLang, "en-US"}
	}
	ffBytes, err := json.MarshalIndent(map[string]any{"policies": policies}, "", "  ")
	if err != nil {
		return "", err
	}

	sshKeysBlock := ""
	if len(sshKeys) > 0 {
		b64 := base64.StdEncoding.EncodeToString([]byte(strings.Join(sshKeys, "\n") + "\n"))
		sshKeysBlock = fmt.Sprintf(`if id -u %s >/dev/null 2>&1; then
  install -d -m 0700 -o %s -g %s /home/%s/.ssh
  base64 -d <<\OSCAR_SSH_KEYS_B64 > /home/%s/.ssh/authorized_keys
%s
OSCAR_SSH_KEYS_B64
  chown %s:%s /home/%s/.ssh/authorized_keys
  chmod 0600 /home/%s/.ssh/authorized_keys
fi
`, username, username, username, username, username, b64, username, username, username, username)
	}

	desktopInner := fmt.Sprintf(`mkdir -p /etc/oscar /etc/firefox/policies /usr/share/applications /etc/skel/Desktop
printf "%%s\n" "desktop" > /etc/oscar/install-profile
touch /etc/oscar/desktop-profile
chmod 0644 /etc/oscar/install-profile /etc/oscar/desktop-profile
%sif ! id -u %s >/dev/null 2>&1; then
  useradd -m -s /bin/bash -c "OSCAR Local Operator" %s
fi
chpasswd -e <<\OSCAR_OP_PW_EOF
%s:%s
OSCAR_OP_PW_EOF
for _priv_grp in sudo adm docker; do
  gpasswd -d %s "$_priv_grp" >/dev/null 2>&1 || true
done
cat >/usr/local/bin/oscar-open-console <<\OSCAR_OPEN_CONSOLE_EOF
#!/usr/bin/env bash
set -euo pipefail
oscar_host=""
oscar_port=""
url=""
for env_file in /srv/oscar/oscar-*-ubuntu-x86_64-offline-full/.env /srv/oscar/oscar-*/.env; do
  if [ -r "$env_file" ]; then
    while IFS== read -r k v; do
      v=$(printf "%%s" "$v" | tr -d "\r")
      case "$k" in
        OSCAR_HOSTNAME) oscar_host="$v" ;;
        OSCAR_HTTPS_PORT) oscar_port="$v" ;;
      esac
    done < "$env_file"
    break
  fi
done
if [ -n "$oscar_host" ]; then
  oscar_port="${oscar_port:-443}"
  case "$oscar_host" in
    *:* )
      case "$oscar_host" in
        \[*\]) ;;
        *) oscar_host="[$oscar_host]" ;;
      esac
      ;;
  esac
  if [ "$oscar_port" = "443" ]; then
    url="https://${oscar_host}/"
  else
    url="https://${oscar_host}:${oscar_port}/"
  fi
elif [ -r /etc/firefox/policies/policies.json ] && command -v python3 >/dev/null 2>&1; then
  url=$(python3 -c "import json; p=json.load(open(\"/etc/firefox/policies/policies.json\")); bm=p.get(\"policies\",{}).get(\"ManagedBookmarks\",[]); print(next((b.get(\"url\",\"\") for b in bm if isinstance(b,dict) and b.get(\"name\")==\"OSCAR Console\"), \"\"))" 2>/dev/null || true)
fi
if [ -z "$url" ]; then
  oscar_host="${oscar_host:-oscar.local}"
  oscar_port="${oscar_port:-443}"
  if [ "$oscar_port" = "443" ]; then
    url="https://${oscar_host}/"
  else
    url="https://${oscar_host}:${oscar_port}/"
  fi
fi
if command -v firefox >/dev/null 2>&1; then
  exec firefox "$url"
elif [ -x /snap/bin/firefox ]; then
  exec /snap/bin/firefox "$url"
else
  exec xdg-open "$url"
fi
OSCAR_OPEN_CONSOLE_EOF
chmod 0755 /usr/local/bin/oscar-open-console
cat >/usr/share/applications/oscar-console.desktop <<\OSCAR_CONSOLE_DESKTOP_EOF
[Desktop Entry]
Version=1.0
Type=Application
Name=OSCAR Console
Comment=Open the local OSCAR Radiation Portal Monitoring Console in Firefox
Exec=/usr/local/bin/oscar-open-console
Icon=web-browser
Terminal=false
Categories=Network;WebBrowser;
OSCAR_CONSOLE_DESKTOP_EOF
chmod 0755 /usr/share/applications/oscar-console.desktop
cp -f /usr/share/applications/oscar-console.desktop /etc/skel/Desktop/OSCAR-Console.desktop
chmod 0755 /etc/skel/Desktop/OSCAR-Console.desktop
install -d -m 0755 -o %s -g %s /home/%s/Desktop
cp -f /usr/share/applications/oscar-console.desktop /home/%s/Desktop/OSCAR-Console.desktop
chown %s:%s /home/%s/Desktop/OSCAR-Console.desktop
chmod 0755 /home/%s/Desktop/OSCAR-Console.desktop
cat >/usr/share/applications/oscar-first-boot-setup.desktop <<\OSCAR_FIRSTBOOT_DESKTOP_EOF
[Desktop Entry]
Version=1.0
Type=Application
Name=OSCAR First-Boot Setup
Comment=Launch the interactive OSCAR First-Boot Provisioning Wizard
Exec=/bin/bash -lc "if command -v gnome-terminal >/dev/null 2>&1; then exec gnome-terminal -- /usr/local/bin/oscar-wizard; elif command -v ptyxis >/dev/null 2>&1; then exec ptyxis -- /usr/local/bin/oscar-wizard; elif command -v xdg-terminal-exec >/dev/null 2>&1; then exec xdg-terminal-exec /usr/local/bin/oscar-wizard; else exec x-terminal-emulator -e /usr/local/bin/oscar-wizard; fi"
Icon=utilities-terminal
Terminal=false
Categories=System;Settings;
OSCAR_FIRSTBOOT_DESKTOP_EOF
chmod 0755 /usr/share/applications/oscar-first-boot-setup.desktop
if id -u %s >/dev/null 2>&1; then
  install -d -m 0755 -o %s -g %s /home/%s/Desktop
  cp -f /usr/share/applications/oscar-first-boot-setup.desktop /home/%s/Desktop/OSCAR-First-Boot-Setup.desktop
  chown %s:%s /home/%s/Desktop/OSCAR-First-Boot-Setup.desktop
  chmod 0755 /home/%s/Desktop/OSCAR-First-Boot-Setup.desktop
fi
mkdir -p /usr/local/libexec /etc/xdg/autostart /etc/skel/.config/gnome-initial-setup
cat >/usr/local/libexec/oscar-trust-desktop-launchers.sh <<\OSCAR_TRUST_LAUNCHERS_EOF
#!/usr/bin/env bash
set -u
if id -Gn 2>/dev/null | tr " " "\n" | grep -Fxq sudo; then
  if [ -f /usr/share/applications/oscar-first-boot-setup.desktop ] && [ ! -f /etc/oscar/wizard-completed ] && [ ! -f "$HOME/Desktop/OSCAR-First-Boot-Setup.desktop" ]; then
    mkdir -p "$HOME/Desktop" 2>/dev/null || true
    cp -f /usr/share/applications/oscar-first-boot-setup.desktop "$HOME/Desktop/OSCAR-First-Boot-Setup.desktop" 2>/dev/null || true
  fi
fi
command -v gio >/dev/null 2>&1 || exit 0
for _attempt in 1 2 3 4 5; do
  _ok=true
  for _f in "$HOME/Desktop"/OSCAR-*.desktop; do
    [ -f "$_f" ] || continue
    chmod 0755 "$_f" 2>/dev/null || true
    if ! gio set -t string "$_f" metadata::trusted true 2>/dev/null; then
      _ok=false
    fi
  done
  $_ok && exit 0
  sleep 1
done
exit 0
OSCAR_TRUST_LAUNCHERS_EOF
chmod 0755 /usr/local/libexec/oscar-trust-desktop-launchers.sh
cat >/etc/xdg/autostart/oscar-trust-desktop-launchers.desktop <<\OSCAR_TRUST_AUTOSTART_EOF
[Desktop Entry]
Type=Application
Version=1.0
Name=Trust OSCAR Desktop Launchers
Exec=/usr/local/libexec/oscar-trust-desktop-launchers.sh
OnlyShowIn=GNOME;
NoDisplay=true
X-GNOME-Autostart-enabled=true
OSCAR_TRUST_AUTOSTART_EOF
chmod 0644 /etc/xdg/autostart/oscar-trust-desktop-launchers.desktop
printf "yes\n" > /etc/skel/.config/gnome-initial-setup-done
printf "yes\n" > /etc/skel/.config/gnome-initial-setup/upgrade-26.04-done
chmod 0644 /etc/skel/.config/gnome-initial-setup-done /etc/skel/.config/gnome-initial-setup/upgrade-26.04-done
for _gis_user in %s %s; do
  if id -u "$_gis_user" >/dev/null 2>&1; then
    install -d -m 0755 -o "$_gis_user" -g "$_gis_user" "/home/$_gis_user/.config" "/home/$_gis_user/.config/gnome-initial-setup"
    printf "yes\n" > "/home/$_gis_user/.config/gnome-initial-setup-done"
    printf "yes\n" > "/home/$_gis_user/.config/gnome-initial-setup/upgrade-26.04-done"
    chown "$_gis_user:$_gis_user" "/home/$_gis_user/.config/gnome-initial-setup-done" "/home/$_gis_user/.config/gnome-initial-setup/upgrade-26.04-done"
    chmod 0644 "/home/$_gis_user/.config/gnome-initial-setup-done" "/home/$_gis_user/.config/gnome-initial-setup/upgrade-26.04-done"
  fi
done
# Suppress GNOME Software Updater popups for non-admin desktop operator user (OS updates managed in OSCAR /health)
if id -u %s >/dev/null 2>&1; then
  install -d -m 0755 -o %s -g %s /home/%s/.config/autostart
  cat >/home/%s/.config/autostart/update-notifier.desktop <<\OSCAR_NO_UPDATENOTIFIER_EOF
[Desktop Entry]
Type=Application
Name=Update Notifier
Hidden=true
X-GNOME-Autostart-enabled=false
OSCAR_NO_UPDATENOTIFIER_EOF
  chown %s:%s /home/%s/.config/autostart/update-notifier.desktop
  chmod 0644 /home/%s/.config/autostart/update-notifier.desktop
fi
cat >/etc/firefox/policies/policies.json <<\OSCAR_FIREFOX_POLICIES_EOF
%s
OSCAR_FIREFOX_POLICIES_EOF
chmod 0644 /etc/firefox/policies/policies.json
`,
		sshKeysBlock,
		operatorUser, operatorUser,
		operatorUser, operatorPassHash,
		operatorUser,
		operatorUser, operatorUser, operatorUser,
		operatorUser, operatorUser, operatorUser, operatorUser, operatorUser,
		username, username, username, username,
		username, username, username, username, username,
		username, operatorUser,
		operatorUser, operatorUser, operatorUser, operatorUser,
		operatorUser, operatorUser, operatorUser, operatorUser, operatorUser,
		string(ffBytes),
	)

	if strings.Contains(desktopInner, "'") {
		return "", errors.New("internal error: unexpected single quote in desktop late-command body")
	}

	rawLines := strings.Split(strings.TrimRight(desktopInner, "\n"), "\n")
	for i, ln := range rawLines {
		if ln != "" {
			rawLines[i] = "      " + ln
		}
	}

	return "    # Standalone Workstation (Ubuntu Desktop + Local Firefox) provisioning\n" +
		"    - |\n" +
		"      curtin in-target --target=/target -- bash -euc '\n" +
		strings.Join(rawLines, "\n") + "\n" +
		"      '\n" +
		"    - curtin in-target --target=/target -- sh -c \"mkdir -p /etc/dconf/profile /etc/dconf/db/local.d && printf 'user-db:user\\nsystem-db:local\\n' > /etc/dconf/profile/user && printf \\\"[org/gnome/settings-daemon/plugins/power]\\nsleep-inactive-ac-type='nothing'\\nsleep-inactive-ac-timeout=0\\n\\n[com/ubuntu/update-notifier]\\nno-show-notifications=true\\n\\\" > /etc/dconf/db/local.d/00-oscar-workstation && chmod 0644 /etc/dconf/profile/user /etc/dconf/db/local.d/00-oscar-workstation && dconf update || true\"\n", nil
}

// PatchGrubCfg rewrites boot/grub/grub.cfg on UBUNTU_LIVE atomically (refusing symlinks),
// preserving UEFI Secure Boot signatures (only built-in shim_lock-safe GRUB commands are used).
//
// When unattended is false (the default for all OSCAR Imager GUI builds and default CLI builds),
// entry 0 is a Safe Default ("Cancel - Boot Existing OS") that runs `exit 1` after 30 seconds so
// leaving the USB plugged into any workstation or server across a reboot can NEVER accidentally
// wipe an internal drive. Intentional installation requires two explicit confirmations via the
// "INSTALL OSCAR (ERASES Internal NVMe/SSD) ->" submenu.
//
// When unattended is true (--unattended CLI opt-in for KVM CI or blank-server factory imaging),
// entry 0 auto-boots the OSCAR autoinstall after a 5-second countdown.
func PatchGrubCfg(grubCfgPath string, unattended bool) error {
	fi, err := os.Lstat(grubCfgPath)
	if err != nil {
		return fmt.Errorf("grub.cfg not found: %w", err)
	}
	if fi.Mode()&os.ModeSymlink != 0 || !fi.Mode().IsRegular() {
		return fmt.Errorf("grub.cfg is not a regular non-symlink file: %s", grubCfgPath)
	}
	raw, err := os.ReadFile(grubCfgPath)
	if err != nil {
		return err
	}
	text := string(raw)

	wantMarker := grubPatchedSafeMarker
	otherMarker := grubPatchedUnattendedMarker
	if unattended {
		wantMarker = grubPatchedUnattendedMarker
		otherMarker = grubPatchedSafeMarker
	}
	if strings.Contains(text, wantMarker) {
		return nil
	}
	if strings.Contains(text, otherMarker) {
		return fmt.Errorf("grub.cfg was already patched in a different boot mode: %s", grubCfgPath)
	}

	type grubEntry struct {
		title string
		body  string
	}
	var bootEntries []grubEntry
	matches := reGrubMenuEntry.FindAllStringSubmatch(text, -1)
	for _, m := range matches {
		origTitle := strings.TrimSpace(m[1])
		body := m[2]
		if !reGrubKernel.MatchString(body) {
			continue
		}
		patchedBody := reGrubKernel.ReplaceAllStringFunc(body, func(line string) string {
			sub := reGrubKernel.FindStringSubmatch(line)
			if len(sub) != 3 {
				return line
			}
			prefix, suffix := sub[1], sub[2]
			if reHasAutoInst.MatchString(prefix) {
				return line
			}
			return strings.TrimRight(prefix, " \t") + " " + grubAutoinstallInject + " " + suffix
		})
		bootEntries = append(bootEntries, grubEntry{title: origTitle, body: strings.Trim(patchedBody, "\r\n")})
	}
	if len(bootEntries) == 0 {
		return fmt.Errorf("no /casper/vmlinuz kernel boot entry found in %s", grubCfgPath)
	}

	entryFlavor := func(origTitle string, idx int) string {
		if idx == 0 {
			return ""
		}
		low := strings.ToLower(origTitle)
		switch {
		case strings.Contains(low, "hwe"):
			return " (HWE kernel)"
		case strings.Contains(low, "safe graphics"):
			return " (safe graphics)"
		default:
			return fmt.Sprintf(" (%s)", origTitle)
		}
	}

	var b strings.Builder
	b.WriteString(wantMarker + "\n")
	b.WriteString("set default=0\n")
	if unattended {
		b.WriteString("set timeout=5\n\n")
	} else {
		b.WriteString("set timeout=30\n\n")
	}
	b.WriteString("loadfont unicode\n\n")
	b.WriteString("set menu_color_normal=white/black\n")
	b.WriteString("set menu_color_highlight=black/light-gray\n\n")

	if unattended {
		for i, e := range bootEntries {
			label := "INSTALL OSCAR (Unattended - ERASES Internal NVMe/SSD)" + entryFlavor(e.title, i)
			b.WriteString(fmt.Sprintf("menuentry %q {\n", label))
			for _, ln := range strings.Split(e.body, "\n") {
				b.WriteString("\t" + strings.TrimSpace(ln) + "\n")
			}
			b.WriteString("}\n")
		}
		b.WriteString("\ngrub_platform\nif [ \"$grub_platform\" = \"efi\" ]; then\n")
		b.WriteString("menuentry 'Boot from next volume' {\n\texit 1\n}\n")
		b.WriteString("menuentry 'UEFI Firmware Settings' {\n\tfwsetup\n}\n")
		b.WriteString("fi\n")
	} else {
		b.WriteString("menuentry \"Cancel - Boot Existing OS (Safe Default)\" {\n")
		b.WriteString("\texit 1\n")
		b.WriteString("}\n\n")
		b.WriteString("submenu \"INSTALL OSCAR (ERASES Internal NVMe/SSD) ->\" {\n")
		b.WriteString("\tset default=0\n")
		b.WriteString("\tmenuentry \"Cancel - Go Back / Boot Existing OS\" {\n")
		b.WriteString("\t\texit 1\n")
		b.WriteString("\t}\n")
		for i, e := range bootEntries {
			label := "CONFIRM: ERASE Internal NVMe/SSD & Install OSCAR" + entryFlavor(e.title, i)
			b.WriteString(fmt.Sprintf("\tmenuentry %q {\n", label))
			for _, ln := range strings.Split(e.body, "\n") {
				b.WriteString("\t\t" + strings.TrimSpace(ln) + "\n")
			}
			b.WriteString("\t}\n")
		}
		b.WriteString("}\n\n")
		b.WriteString("grub_platform\nif [ \"$grub_platform\" = \"efi\" ]; then\n")
		b.WriteString("menuentry 'UEFI Firmware Settings' {\n\tfwsetup\n}\n")
		b.WriteString("fi\n")
	}

	return writeFileAtomic(grubCfgPath, []byte(b.String()), 0o644)
}

func replaceFirstSubmatch(re *regexp.Regexp, src, replacement string) string {
	loc := re.FindStringSubmatchIndex(src)
	if len(loc) < 4 {
		return src
	}
	return src[:loc[3]] + replacement + src[loc[1]:]
}

func replaceFirstLiteral(re *regexp.Regexp, src, replacement string) string {
	loc := re.FindStringIndex(src)
	if loc == nil {
		return src
	}
	return src[:loc[0]] + replacement + src[loc[1]:]
}

func replaceFirstStrict(re *regexp.Regexp, src, expandTemplate string) (string, bool) {
	loc := re.FindStringSubmatchIndex(src)
	if loc == nil {
		return src, false
	}
	expanded := re.ExpandString(nil, expandTemplate, src, loc)
	return src[:loc[0]] + string(expanded) + src[loc[1]:], true
}

func writeFileAtomic(destPath string, content []byte, mode os.FileMode) error {
	dir := filepath.Dir(destPath)
	if err := os.MkdirAll(dir, 0o755); err != nil {
		return err
	}
	tmp, err := os.CreateTemp(dir, "."+filepath.Base(destPath)+".tmp.*")
	if err != nil {
		return err
	}
	tmpPath := tmp.Name()
	ok := false
	defer func() {
		if !ok {
			_ = os.Remove(tmpPath)
		}
	}()
	if _, err := tmp.Write(content); err != nil {
		_ = tmp.Close()
		return err
	}
	if err := tmp.Chmod(mode); err != nil {
		_ = tmp.Close()
		return err
	}
	if err := tmp.Sync(); err != nil {
		_ = tmp.Close()
		return err
	}
	if err := tmp.Close(); err != nil {
		return err
	}
	if err := os.Rename(tmpPath, destPath); err != nil {
		return err
	}
	ok = true
	return nil
}
