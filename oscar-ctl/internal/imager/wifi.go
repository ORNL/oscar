package imager

import (
	"errors"
	"fmt"
	"regexp"
	"strings"

	"github.com/ORNL/oscar/oscar-ctl/internal/crypto"
)

var isoCountryRe = regexp.MustCompile(`^[A-Z]{2}$`)

func shDoubleQuote(val string) string {
	r := strings.NewReplacer(
		`\`, `\\`,
		`"`, `\"`,
		`$`, `\$`,
		"`", "\\`",
	)
	return `"` + r.Replace(val) + `"`
}

// BuildWiFiSeedEnv validates optional Wi-Fi staging inputs and emits a safe wifi.env seed file
// with 100% parity to oscar-installer-lib.py:build_wifi_seed_env.
// In default wpa2-psk mode, only the 64-hex IEEE 802.11i PBKDF2-HMAC-SHA1 PSK is emitted (never plaintext).
func BuildWiFiSeedEnv(ssid, password, security, country string, hidden bool) (string, error) {
	ssidClean := strings.TrimSpace(ssid)
	if ssidClean == "" || len([]byte(ssidClean)) > 32 {
		return "", errors.New("Wi-Fi SSID must be 1-32 printable UTF-8 bytes")
	}
	for _, r := range ssidClean {
		if r < 32 || r == 127 {
			return "", errors.New("Wi-Fi SSID must not contain control characters")
		}
	}

	sec := strings.ToLower(strings.TrimSpace(security))
	if sec == "" {
		sec = "wpa2-psk"
	}
	if sec != "wpa2-psk" && sec != "wpa3-sae" && sec != "open" {
		return "", fmt.Errorf("unsupported Wi-Fi security mode: %q (expected wpa2-psk, wpa3-sae, or open)", security)
	}

	cc := strings.ToUpper(strings.TrimSpace(country))
	if cc == "" {
		cc = "US"
	}
	if !isoCountryRe.MatchString(cc) {
		return "", fmt.Errorf("invalid Wi-Fi country code: %q (expected 2-letter ISO code such as US)", country)
	}

	hiddenStr := "false"
	if hidden {
		hiddenStr = "true"
	}

	lines := []string{
		"# Optional OSCAR Wi-Fi staging seed (WPA2/WPA3-Personal; consumed and removed on first boot)",
		"WIFI_SSID=" + shDoubleQuote(ssidClean),
		fmt.Sprintf(`WIFI_SECURITY="%s"`, sec),
		fmt.Sprintf(`WIFI_COUNTRY="%s"`, cc),
		fmt.Sprintf(`WIFI_HIDDEN="%s"`, hiddenStr),
	}

	switch sec {
	case "wpa2-psk":
		pskHex, err := crypto.DeriveWPA2PSK(ssidClean, password)
		if err != nil {
			return "", err
		}
		lines = append(lines, fmt.Sprintf(`WIFI_PSK="%s"`, pskHex))
	case "wpa3-sae":
		if len(password) < 8 || len(password) > 63 {
			return "", errors.New("WPA3-SAE Wi-Fi passphrase must be 8-63 printable characters")
		}
		for _, r := range password {
			if r < 32 || r == 127 {
				return "", errors.New("WPA3-SAE Wi-Fi passphrase must not contain control characters")
			}
		}
		lines = append(lines, "WIFI_PASSWORD="+shDoubleQuote(password))
	}

	return strings.Join(lines, "\n") + "\n", nil
}

// BuildSiteNetworkEnv builds an optional static site-network.env seed file.
func BuildSiteNetworkEnv(hostname, staticIP, gateway, dns, ntp string) string {
	lines := []string{
		"PRIMARY_IP_CIDR=" + shDoubleQuote(strings.TrimSpace(staticIP)),
	}
	if gw := strings.TrimSpace(gateway); gw != "" {
		lines = append(lines, "PRIMARY_GATEWAY="+shDoubleQuote(gw))
	}
	if d := strings.TrimSpace(dns); d != "" {
		lines = append(lines, "PRIMARY_DNS="+shDoubleQuote(d))
	}
	if n := strings.TrimSpace(ntp); n != "" {
		lines = append(lines, "LOCAL_NTP_SERVERS="+shDoubleQuote(n))
	}
	lines = append(lines, "OSCAR_SITE_HOSTNAME="+shDoubleQuote(strings.TrimSpace(hostname)))
	return strings.Join(lines, "\n") + "\n"
}
