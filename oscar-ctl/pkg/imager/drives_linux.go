//go:build linux

package imager

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
)

type lsblkOutput struct {
	BlockDevices []lsblkNode `json:"blockdevices"`
}

type lsblkNode struct {
	Name        string      `json:"name"`
	Type        string      `json:"type"`
	Tran        *string     `json:"tran"`
	RM          any         `json:"rm"` // bool on newer util-linux, int/string on older
	RO          any         `json:"ro"`
	Size        any         `json:"size"`
	Model       *string     `json:"model"`
	Serial      *string     `json:"serial"`
	Label       *string     `json:"label"`
	Mountpoint  *string     `json:"mountpoint"`
	Mountpoints []*string   `json:"mountpoints"`
	Children    []lsblkNode `json:"children"`
}

func parseLSBLKBool(v any) bool {
	switch x := v.(type) {
	case bool:
		return x
	case float64:
		return x != 0
	case string:
		return x == "1" || strings.EqualFold(x, "true")
	default:
		return false
	}
}

func parseLSBLKUint64(v any) uint64 {
	switch x := v.(type) {
	case float64:
		if x < 0 {
			return 0
		}
		return uint64(x)
	case string:
		n, _ := strconv.ParseUint(strings.TrimSpace(x), 10, 64)
		return n
	default:
		return 0
	}
}

func strPtr(p *string) string {
	if p == nil {
		return ""
	}
	return strings.TrimSpace(*p)
}

func queryLSBLK(ctx context.Context) (*lsblkOutput, error) {
	cmd := exec.CommandContext(ctx, "lsblk", "-J", "-b", "-p", "-o",
		"NAME,TYPE,TRAN,RM,RO,SIZE,MODEL,SERIAL,LABEL,MOUNTPOINT,MOUNTPOINTS")
	cmd.Stdin = nil
	out, err := cmd.Output()
	if err != nil {
		return nil, fmt.Errorf("lsblk failed: %w", err)
	}
	var parsed lsblkOutput
	if err := json.Unmarshal(out, &parsed); err != nil {
		return nil, fmt.Errorf("parse lsblk JSON: %w", err)
	}
	return &parsed, nil
}

func protectedLinuxDisks(nodes []lsblkNode) map[string]string {
	protected := make(map[string]string)
	var walk func(list []lsblkNode, topDisk string, topRM bool)
	walk = func(list []lsblkNode, topDisk string, topRM bool) {
		for _, n := range list {
			curTop := topDisk
			curRM := topRM
			if n.Type == "disk" {
				curTop = n.Name
				curRM = parseLSBLKBool(n.RM)
			}
			lbl := strPtr(n.Label)
			if isProtectedOscarLabel(lbl) && curTop != "" {
				protected[curTop] = fmt.Sprintf("contains protected OSCAR volume %q", lbl)
			}
			var mps []string
			if mp := strPtr(n.Mountpoint); mp != "" {
				mps = append(mps, mp)
			}
			for _, mp := range n.Mountpoints {
				if s := strPtr(mp); s != "" {
					mps = append(mps, s)
				}
			}
			for _, mp := range mps {
				if curTop == "" {
					continue
				}
				if isProtectedLinuxMountpoint(mp) {
					protected[curTop] = fmt.Sprintf("mounted system/OSCAR path %s", mp)
				} else if !curRM && isNonRemovableSystemMount(mp) {
					protected[curTop] = fmt.Sprintf("non-removable disk mounted at %s", mp)
				}
			}
			walk(n.Children, curTop, curRM)
		}
	}
	walk(nodes, "", false)
	return protected
}

// ListSafeUSBDrives enumerates candidate removable USB drives on Linux while strictly excluding
// OS/root/boot/var/home/OSCAR storage disks, internal NVMe drives, and OSCAR_BACKUP drives.
func ListSafeUSBDrives(ctx context.Context) ([]DriveInfo, error) {
	data, err := queryLSBLK(ctx)
	if err != nil {
		return nil, err
	}
	return FilterSafeLinuxDrives(data.BlockDevices), nil
}

// FilterSafeLinuxDrives applies the deterministic Linux drive-safety filter (exported for unit testing).
func FilterSafeLinuxDrives(devices []lsblkNode) []DriveInfo {
	protected := protectedLinuxDisks(devices)
	var drives []DriveInfo
	for _, n := range devices {
		if n.Type != "disk" {
			continue
		}
		if _, isProt := protected[n.Name]; isProt {
			continue
		}
		base := filepath.Base(n.Name)
		if strings.HasPrefix(base, "nvme") || strings.HasPrefix(base, "loop") || strings.HasPrefix(base, "ram") || strings.HasPrefix(base, "zram") {
			continue
		}
		tran := strings.ToLower(strPtr(n.Tran))
		rm := parseLSBLKBool(n.RM)
		if tran != "usb" && !rm {
			continue
		}
		sz := parseLSBLKUint64(n.Size)
		if sz < minDisplayUSBBytes {
			continue
		}
		if !rm && sz >= maxCandidateUSBBytes {
			continue
		}
		label := strPtr(n.Model)
		if label == "" {
			label = base
		}
		bus := strings.ToUpper(tran)
		if bus == "" {
			bus = "USB"
		}
		drives = append(drives, DriveInfo{
			ID:         n.Name,
			Label:      label,
			SizeBytes:  sz,
			SizeHuman:  FormatBytesHuman(sz),
			Bus:        bus,
			Serial:     strPtr(n.Serial),
			IsReadOnly: parseLSBLKBool(n.RO),
		})
	}
	return drives
}

// ValidateSafeUSBDevice independently verifies targetDevice is a safe, writable removable USB whole disk.
func ValidateSafeUSBDevice(ctx context.Context, targetDevice, profile string) (*DriveInfo, error) {
	if strings.TrimSpace(targetDevice) == "" {
		return nil, errors.New("target USB device path is required")
	}
	realDev, err := filepath.EvalSymlinks(targetDevice)
	if err != nil {
		return nil, fmt.Errorf("resolve block device %s: %w", targetDevice, err)
	}
	fi, err := os.Stat(realDev)
	if err != nil {
		return nil, fmt.Errorf("block device does not exist: %s", realDev)
	}
	if fi.Mode()&os.ModeDevice == 0 {
		return nil, fmt.Errorf("target is not a block device: %s", realDev)
	}
	base := filepath.Base(realDev)
	if strings.HasPrefix(base, "nvme") {
		return nil, fmt.Errorf("refusing internal PCIe NVMe device %s", realDev)
	}

	data, err := queryLSBLK(ctx)
	if err != nil {
		return nil, err
	}
	protected := protectedLinuxDisks(data.BlockDevices)
	if reason, bad := protected[realDev]; bad {
		return nil, fmt.Errorf("refusing protected OS / OSCAR / backup disk %s (%s)", realDev, reason)
	}

	var matched *lsblkNode
	for i := range data.BlockDevices {
		if data.BlockDevices[i].Name == realDev {
			matched = &data.BlockDevices[i]
			break
		}
	}
	if matched == nil || matched.Type != "disk" {
		return nil, fmt.Errorf("%s is not a whole disk (pass e.g. /dev/sdb, not a partition like /dev/sdb1)", realDev)
	}
	tran := strings.ToLower(strPtr(matched.Tran))
	rm := parseLSBLKBool(matched.RM)
	if tran != "usb" && !rm {
		return nil, fmt.Errorf("refusing non-USB / non-removable disk %s (TRAN=%s RM=%v)", realDev, tran, rm)
	}
	if parseLSBLKBool(matched.RO) {
		return nil, fmt.Errorf("USB drive %s is read-only (hardware write-protect or DLP policy)", realDev)
	}

	minBytes, retailGB := requiredUSBBytes(profile)
	sz := parseLSBLKUint64(matched.Size)
	if !rm && sz >= maxCandidateUSBBytes {
		return nil, fmt.Errorf("refusing non-removable multi-terabyte external USB disk %s (%s)", realDev, FormatBytesHuman(sz))
	}
	if sz < minBytes {
		return nil, fmt.Errorf("USB drive %s (%s) is smaller than the %d GB (%s minimum) required for profile %s", realDev, FormatBytesHuman(sz), retailGB, FormatBytesHuman(minBytes), profile)
	}
	label := strPtr(matched.Model)
	if label == "" {
		label = base
	}
	return &DriveInfo{
		ID:        realDev,
		Label:     label,
		SizeBytes: sz,
		SizeHuman: FormatBytesHuman(sz),
		Bus:       strings.ToUpper(tran),
		Serial:    strPtr(matched.Serial),
	}, nil
}
