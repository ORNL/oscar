//go:build linux

package imager

import "testing"

func strp(s string) *string { return &s }

func TestFilterSafeLinuxDrivesProtectsOSAndBackupDisks(t *testing.T) {
	devices := []lsblkNode{
		// 1. Internal NVMe OS disk — MUST be excluded
		{
			Name: "/dev/nvme0n1", Type: "disk", Tran: strp("nvme"), RM: false, Size: float64(512 * 1024 * 1024 * 1024),
			Model: strp("Samsung NVMe"),
			Children: []lsblkNode{
				{Name: "/dev/nvme0n1p1", Type: "part", Mountpoint: strp("/boot/efi")},
				{Name: "/dev/nvme0n1p2", Type: "part", Mountpoint: strp("/")},
			},
		},
		// 2. USB SSD carrying OSCAR_BACKUP — MUST be excluded
		{
			Name: "/dev/sda", Type: "disk", Tran: strp("usb"), RM: true, Size: float64(2000 * 1024 * 1024 * 1024),
			Model: strp("SanDisk Extreme Backup"),
			Children: []lsblkNode{
				{Name: "/dev/sda1", Type: "part", Label: strp("OSCAR_BACKUP")},
			},
		},
		// 3. Internal SATA disk (non-USB, RM=0) — MUST be excluded
		{
			Name: "/dev/sdb", Type: "disk", Tran: strp("sata"), RM: false, Size: float64(1000 * 1024 * 1024 * 1024),
			Model: strp("WD Red"),
		},
		// 4. Tiny 1 GiB USB stick — MUST be excluded
		{
			Name: "/dev/sdc", Type: "disk", Tran: strp("usb"), RM: true, Size: float64(1 * 1024 * 1024 * 1024),
			Model: strp("Tiny USB"),
		},
		// 5. Valid 32 GiB removable USB flash drive — MUST be included
		{
			Name: "/dev/sdd", Type: "disk", Tran: strp("usb"), RM: true, RO: false, Size: float64(32 * 1024 * 1024 * 1024),
			Model: strp("SanDisk Ultra 3.2"), Serial: strp("ABC123"),
		},
	}

	got := FilterSafeLinuxDrives(devices)
	if len(got) != 1 {
		t.Fatalf("expected exactly 1 safe USB drive, got %d: %+v", len(got), got)
	}
	if got[0].ID != "/dev/sdd" || got[0].Label != "SanDisk Ultra 3.2" || got[0].Bus != "USB" {
		t.Fatalf("unexpected safe drive entry: %+v", got[0])
	}
}
