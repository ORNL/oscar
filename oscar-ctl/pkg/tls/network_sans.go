package tls

import (
	"context"
	"encoding/json"
	"net"
	"os"
	"os/exec"
	"regexp"
	"strings"
	"time"
)

// NetworkDiscoveryOptions configures automatic LAN, staged-netplan, and Tailscale SAN discovery.
type NetworkDiscoveryOptions struct {
	StagedNetplanPath string
	SkipInterfaces    bool
	SkipTailscale     bool
	// TailscaleStatusJSONFn overrides `tailscale status --json` in unit tests.
	TailscaleStatusJSONFn func(ctx context.Context) ([]byte, error)
}

var (
	stagedNetplanIPv4Re = regexp.MustCompile(`^\s*-\s*([0-9]{1,3}(?:\.[0-9]{1,3}){3})/[0-9]{1,2}\s*$`)
	ignoredIfacePrefix  = []string{"lo", "docker", "br-", "veth", "virbr", "cni", "podman"}
)

// DiscoverNetworkSANs gathers host LAN IPv4 addresses, Tailscale IPv4/IPv6 addresses,
// pre-staged netplan static IPv4 addresses (/etc/oscar/staged-netplan/90-oscar-site.yaml),
// and Tailscale MagicDNS hostname — matching `dist/release/oscar-setup.sh:detect_network_tls_sans`.
func DiscoverNetworkSANs(ctx context.Context, opts NetworkDiscoveryOptions) []string {
	var out []string
	seen := map[string]struct{}{}
	add := func(candidate string) {
		v := cleanSANValue(candidate)
		if v == "" || ValidateHostname(v) != nil {
			return
		}
		key := strings.ToLower(v)
		if _, ok := seen[key]; ok {
			return
		}
		seen[key] = struct{}{}
		out = append(out, v)
	}

	if !opts.SkipInterfaces {
		if ifaces, err := net.Interfaces(); err == nil {
			for _, iface := range ifaces {
				if iface.Flags&net.FlagUp == 0 || iface.Flags&net.FlagLoopback != 0 {
					continue
				}
				if shouldIgnoreInterface(iface.Name) {
					continue
				}
				isTailscale := strings.HasPrefix(strings.ToLower(iface.Name), "tailscale")
				addrs, err := iface.Addrs()
				if err != nil {
					continue
				}
				for _, a := range addrs {
					var ip net.IP
					switch v := a.(type) {
					case *net.IPNet:
						ip = v.IP
					case *net.IPAddr:
						ip = v.IP
					}
					if ip == nil || !ip.IsGlobalUnicast() || ip.IsLinkLocalUnicast() || ip.IsLoopback() {
						continue
					}
					if v4 := ip.To4(); v4 != nil {
						add(v4.String())
						continue
					}
					// Match oscar-setup.sh: omit rotating SLAAC IPv6 addresses unless on tailscale*.
					if isTailscale {
						add(ip.String())
					}
				}
			}
		}
	}

	netplanPath := opts.StagedNetplanPath
	if netplanPath == "" {
		netplanPath = "/etc/oscar/staged-netplan/90-oscar-site.yaml"
	}
	if raw, err := os.ReadFile(netplanPath); err == nil {
		for _, ip := range ParseStagedNetplanIPv4s(string(raw)) {
			add(ip)
		}
	}

	if !opts.SkipTailscale {
		var raw []byte
		var err error
		if opts.TailscaleStatusJSONFn != nil {
			raw, err = opts.TailscaleStatusJSONFn(ctx)
		} else if _, lpErr := exec.LookPath("tailscale"); lpErr == nil {
			tctx, cancel := context.WithTimeout(ctx, 2*time.Second)
			cmd := exec.CommandContext(tctx, "tailscale", "status", "--json")
			cmd.Stdin = nil
			raw, err = cmd.Output()
			cancel()
		}
		if err == nil && len(raw) > 0 {
			if dnsName := ParseTailscaleDNSName(raw); dnsName != "" {
				add(dnsName)
			}
		}
	}

	return out
}

// ParseStagedNetplanIPv4s extracts static IPv4 CIDR host addresses from staged netplan YAML.
func ParseStagedNetplanIPv4s(yamlContent string) []string {
	var ips []string
	for _, line := range strings.Split(yamlContent, "\n") {
		m := stagedNetplanIPv4Re.FindStringSubmatch(strings.TrimSuffix(line, "\r"))
		if len(m) == 2 {
			if ip := net.ParseIP(m[1]); ip != nil && ip.To4() != nil {
				ips = append(ips, ip.To4().String())
			}
		}
	}
	return ips
}

// ParseTailscaleDNSName extracts Self.DNSName (trimmed of trailing dot) from `tailscale status --json`.
func ParseTailscaleDNSName(statusJSON []byte) string {
	var parsed struct {
		Self struct {
			DNSName string `json:"DNSName"`
		} `json:"Self"`
	}
	if err := json.Unmarshal(statusJSON, &parsed); err != nil {
		return ""
	}
	name := strings.TrimSuffix(strings.TrimSpace(parsed.Self.DNSName), ".")
	if name == "" || ValidateHostname(name) != nil {
		return ""
	}
	return name
}

func shouldIgnoreInterface(name string) bool {
	lower := strings.ToLower(strings.TrimSpace(name))
	if lower == "lo" {
		return true
	}
	for _, p := range ignoredIfacePrefix {
		if p == "lo" {
			continue
		}
		if strings.HasPrefix(lower, p) {
			return true
		}
	}
	return false
}
