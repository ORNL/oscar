package imager

import (
	"os"
	"path/filepath"
	"strings"
)

// maxCandidateUSBBytes caps automatic removable USB discovery at 1 TiB so multi-terabyte
// external backup HDDs/RAID enclosures never appear alongside 8-512 GB installer sticks.
const maxCandidateUSBBytes = uint64(1) << 40

// isProtectedOscarLabel reports whether a filesystem volume label belongs to an OSCAR
// storage, backup, vault, or archive disk that must NEVER be offered for USB erasure.
// Previously-imaged OSCAR autoinstall USB partitions (OSCAR_MEDIA, OSCAR_EFI, UBUNTU_LIVE,
// CIDATA) remain explicitly re-flashable.
func isProtectedOscarLabel(label string) bool {
	lbl := strings.ToUpper(strings.TrimSpace(label))
	if lbl == "" {
		return false
	}
	switch lbl {
	case "OSCAR_MEDIA", "OSCAR_EFI", "UBUNTU_LIVE", "CIDATA":
		return false
	}
	return strings.HasPrefix(lbl, "OSCAR_") || strings.HasPrefix(lbl, "OSCAR-")
}

// isProtectedLinuxMountpoint reports whether a mountpoint belongs to the host OS,
// an OSCAR data/backup tree, or a directory containing OSCAR storage/backup identity markers.
func isProtectedLinuxMountpoint(mp string) bool {
	mp = strings.TrimSpace(mp)
	if mp == "" {
		return false
	}
	if mp == "/" || mp == "/boot" || mp == "/boot/efi" || mp == "/var" ||
		mp == "/home" || mp == "/usr" || mp == "/opt" || mp == "/etc" ||
		strings.HasPrefix(mp, "/srv/oscar") ||
		strings.HasPrefix(mp, "/mnt/oscar") ||
		strings.HasPrefix(mp, "/var/lib/oscar") {
		return true
	}
	for _, marker := range []string{".oscar-storage-root", ".oscar-usb-backup", "OSCAR_BACKUP_MARKER"} {
		if _, err := os.Stat(filepath.Join(mp, marker)); err == nil {
			return true
		}
	}
	return false
}

// isNonRemovableAutoMountSafe reports whether a mountpoint on a fixed (rm=false) USB disk
// looks like a normal desktop auto-mount (/media/... or /run/media/...) rather than a
// permanently configured system/server mount (e.g. /mnt/... or /srv/...).
func isNonRemovableSystemMount(mp string) bool {
	mp = strings.TrimSpace(mp)
	if mp == "" {
		return false
	}
	return !strings.HasPrefix(mp, "/media/") && !strings.HasPrefix(mp, "/run/media/")
}

// requiredUSBBytes returns the minimum physical USB capacity in bytes and user-facing retail GB label.
func requiredUSBBytes(profile string) (minBytes uint64, retailGB int) {
	if profile == ProfileDesktop {
		return minUSBBytesDesktop, 16
	}
	return minUSBBytesServer, 8
}
