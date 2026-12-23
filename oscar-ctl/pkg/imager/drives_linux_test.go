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
		// 5. Fixed 7.3 TB USB HDD carrying OSCAR_VAULT mounted under /mnt/oscar-vault — MUST be excluded
		{
			Name: "/dev/sde", Type: "disk", Tran: strp("usb"), RM: false, Size: float64(8001563221504),
			Model: strp("Expansion HDD"),
			Children: []lsblkNode{
				{Name: "/dev/sde1", Type: "part", Label: strp("OSCAR_VAULT"), Mountpoints: []*string{strp("/mnt/oscar-vault/oscar-10yr")}},
			},
		},
		// 6. Fixed 232.9 GB unmounted USB SSD carrying OSCAR_10YR — MUST be excluded
		{
			Name: "/dev/sdf", Type: "disk", Tran: strp("usb"), RM: false, Size: float64(250059350016),
			Model: strp("MobileDataStar"),
			Children: []lsblkNode{
				{Name: "/dev/sdf1", Type: "part", Label: strp("OSCAR_10YR")},
			},
		},
		// 7. Fixed 2 TB unlabeled external USB HDD — MUST be excluded (>= 1 TiB non-removable)
		{
			Name: "/dev/sdg", Type: "disk", Tran: strp("usb"), RM: false, Size: float64(2000398934016),
			Model: strp("External Backup HDD"),
		},
		// 8. Previously-imaged 16 GB retail OSCAR autoinstall USB (UBUNTU_LIVE + CIDATA + OSCAR_MEDIA) — MUST remain re-flashable
		{
			Name: "/dev/sdh", Type: "disk", Tran: strp("usb"), RM: true, RO: false, Size: float64(15525216256),
			Model: strp("USB DISK 2.0"), Serial: strp("REFLASH1"),
			Children: []lsblkNode{
				{Name: "/dev/sdh1", Type: "part", Label: strp("UBUNTU_LIVE")},
				{Name: "/dev/sdh2", Type: "part", Label: strp("CIDATA")},
				{Name: "/dev/sdh3", Type: "part", Label: strp("OSCAR_MEDIA")},
			},
		},
		// 9. Valid 32 GiB removable USB flash drive — MUST be included
		{
			Name: "/dev/sdd", Type: "disk", Tran: strp("usb"), RM: true, RO: false, Size: float64(32 * 1024 * 1024 * 1024),
			Model: strp("SanDisk Ultra 3.2"), Serial: strp("ABC123"),
		},
	}

	got := FilterSafeLinuxDrives(devices)
	if len(got) != 2 {
		t.Fatalf("expected exactly 2 safe USB drives (/dev/sdh + /dev/sdd), got %d: %+v", len(got), got)
	}
	if got[0].ID != "/dev/sdh" || got[1].ID != "/dev/sdd" || got[1].Label != "SanDisk Ultra 3.2" || got[1].Bus != "USB" {
		t.Fatalf("unexpected safe drive entries: %+v", got)
	}
}
