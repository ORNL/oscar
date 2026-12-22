//go:build windows

package tls

import (
	"net"
	"strings"
	"syscall"
	"unsafe"
)

const (
	winAFUnspec            = 0
	winGAAFlagSkipAnycast  = 0x0002
	winGAAFlagSkipMulticst = 0x0004
	winGAAFlagSkipDNSServ  = 0x0008
	winIfOperStatusUp      = 1
	winIfTypeSoftwareLoop  = 24
	winDadStatePreferred   = 4
	winErrorBufferOverflow = 111
)

var (
	modIphlpapiTLS          = syscall.NewLazyDLL("iphlpapi.dll")
	procGetAdaptersAddrsTLS = modIphlpapiTLS.NewProc("GetAdaptersAddresses")
)

type winSocketAddress struct {
	Sockaddr       *syscall.RawSockaddrAny
	SockaddrLength int32
	_              int32
}

type winIPAdapterUnicastAddress struct {
	Length             uint32
	Flags              uint32
	Next               *winIPAdapterUnicastAddress
	Address            winSocketAddress
	PrefixOrigin       int32
	SuffixOrigin       int32
	DadState           int32
	ValidLifetime      uint32
	PreferredLifetime  uint32
	LeaseLifetime      uint32
	OnLinkPrefixLength uint8
	_                  [3]byte
}

type winIPAdapterAddresses struct {
	Length                uint32
	IfIndex               uint32
	Next                  *winIPAdapterAddresses
	AdapterName           *byte
	FirstUnicastAddress   *winIPAdapterUnicastAddress
	FirstAnycastAddress   uintptr
	FirstMulticastAddress uintptr
	FirstDnsServerAddress uintptr
	DnsSuffix             *uint16
	Description           *uint16
	FriendlyName          *uint16
	PhysicalAddress       [8]byte
	PhysicalAddressLength uint32
	Flags                 uint32
	Mtu                   uint32
	IfType                uint32
	OperStatus            uint32
}

// discoverInterfaceIPs queries Win32 GetAdaptersAddresses with exact parity to
// oscar-setup.ps1:573-574: requires OperStatus == Up, DadState == Preferred (4),
// skips Loopback/vEthernet/Docker/WSL/Default Switch/Teredo/isatap adapters,
// and emits IPv6 only on Tailscale* adapters.
func discoverInterfaceIPs(add func(string)) {
	flags := uint32(winGAAFlagSkipAnycast | winGAAFlagSkipMulticst | winGAAFlagSkipDNSServ)
	size := uint32(32 * 1024)
	for attempt := 0; attempt < 4; attempt++ {
		buf := make([]byte, size)
		r, _, _ := procGetAdaptersAddrsTLS.Call(
			uintptr(winAFUnspec),
			uintptr(flags),
			0,
			uintptr(unsafe.Pointer(&buf[0])),
			uintptr(unsafe.Pointer(&size)),
		)
		if r == winErrorBufferOverflow {
			size += 16384
			continue
		}
		if r != 0 {
			return
		}
		for cur := (*winIPAdapterAddresses)(unsafe.Pointer(&buf[0])); cur != nil; cur = cur.Next {
			if cur.OperStatus != winIfOperStatusUp || cur.IfType == winIfTypeSoftwareLoop {
				continue
			}
			alias := utf16PtrToString(cur.FriendlyName)
			if shouldIgnoreInterface(alias) {
				continue
			}
			isTailscale := strings.HasPrefix(strings.ToLower(alias), "tailscale")
			for ua := cur.FirstUnicastAddress; ua != nil; ua = ua.Next {
				if ua.DadState != winDadStatePreferred || ua.Address.Sockaddr == nil {
					continue
				}
				ip := rawSockaddrToIP(ua.Address.Sockaddr)
				if ip == nil || !ip.IsGlobalUnicast() || ip.IsLinkLocalUnicast() || ip.IsLoopback() {
					continue
				}
				if v4 := ip.To4(); v4 != nil {
					add(v4.String())
					continue
				}
				if isTailscale {
					add(ip.String())
				}
			}
		}
		return
	}
}

func rawSockaddrToIP(rsa *syscall.RawSockaddrAny) net.IP {
	switch rsa.Addr.Family {
	case syscall.AF_INET:
		sa := (*syscall.RawSockaddrInet4)(unsafe.Pointer(rsa))
		return net.IPv4(sa.Addr[0], sa.Addr[1], sa.Addr[2], sa.Addr[3])
	case syscall.AF_INET6:
		sa := (*syscall.RawSockaddrInet6)(unsafe.Pointer(rsa))
		ip := make(net.IP, net.IPv6len)
		copy(ip, sa.Addr[:])
		return ip
	default:
		return nil
	}
}

func utf16PtrToString(p *uint16) string {
	if p == nil {
		return ""
	}
	var out []uint16
	for i := 0; i < 512; i++ {
		ch := *(*uint16)(unsafe.Add(unsafe.Pointer(p), uintptr(i)*2))
		if ch == 0 {
			break
		}
		out = append(out, ch)
	}
	return syscall.UTF16ToString(out)
}
