package imager

import "testing"

func TestIsProtectedOscarLabel(t *testing.T) {
	protected := []string{
		"OSCAR_BACKUP", "oscar_backup", "OSCAR_VAULT", "OSCAR_10YR",
		"OSCAR_ARCHIVE", "OSCAR_STORAGE", "OSCAR-BACKUP-01",
	}
	for _, lbl := range protected {
		if !isProtectedOscarLabel(lbl) {
			t.Errorf("expected volume label %q to be protected", lbl)
		}
	}
	allowed := []string{
		"", "USB DISK", "UBUNTU_LIVE", "CIDATA", "OSCAR_MEDIA", "oscar_media", "OSCAR_EFI",
	}
	for _, lbl := range allowed {
		if isProtectedOscarLabel(lbl) {
			t.Errorf("expected volume label %q to remain re-flashable", lbl)
		}
	}
}

func TestRetailUSBCapacityFloors(t *testing.T) {
	// Measured retail 16 GB USB flash drive (USB DISK 2.0): 15,525,216,256 bytes (~14.46 GiB)
	const retail16GB = uint64(15525216256)
	const retail8GB = uint64(7750000000) // ~7.22 GiB

	srvMin, _ := requiredUSBBytes(ProfileServer)
	deskMin, _ := requiredUSBBytes(ProfileDesktop)

	if retail8GB < srvMin {
		t.Fatalf("retail 8 GB stick (%d) must pass server floor (%d)", retail8GB, srvMin)
	}
	if retail8GB >= deskMin {
		t.Fatalf("retail 8 GB stick (%d) must be rejected by desktop floor (%d)", retail8GB, deskMin)
	}
	if retail16GB < deskMin {
		t.Fatalf("retail 16 GB stick (%d / 14.46 GiB) must pass desktop floor (%d)", retail16GB, deskMin)
	}
}
