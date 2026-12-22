//go:build !windows

package tls

import (
	"net"
	"strings"
)

func discoverInterfaceIPs(add func(string)) {
	ifaces, err := net.Interfaces()
	if err != nil {
		return
	}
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
