//go:build windows

package imager

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"os/exec"
	"strconv"
	"strings"
)

type winDiskRecord struct {
	Number          int      `json:"Number"`
	FriendlyName    string   `json:"FriendlyName"`
	SerialNumber    string   `json:"SerialNumber"`
	BusType         string   `json:"BusType"`
	Size            uint64   `json:"Size"`
	IsBoot          bool     `json:"IsBoot"`
	IsSystem        bool     `json:"IsSystem"`
	IsReadOnly      bool     `json:"IsReadOnly"`
	VolumeLabels    []string `json:"VolumeLabels"`
}

func queryWindowsDisks(ctx context.Context) ([]winDiskRecord, error) {
	// Query Storage WMI/CIM via structured JSON output (zero text-table scraping).
	script := `
$disks = @(Get-Disk | Sort-Object Number)
$out = foreach ($d in $disks) {
  $labels = @()
  try {
    $vols = @(Get-Partition -DiskNumber $d.Number -ErrorAction SilentlyContinue | Get-Volume -ErrorAction SilentlyContinue)
    foreach ($v in $vols) {
      if ($v.FileSystemLabel) { $labels += [string]$v.FileSystemLabel }
    }
  } catch {}
  [pscustomobject]@{
    Number = [int]$d.Number
    FriendlyName = [string]$d.FriendlyName
    SerialNumber = [string]$d.SerialNumber
    BusType = [string]$d.BusType
    Size = [uint64]$d.Size
    IsBoot = [bool]$d.IsBoot
    IsSystem = [bool]$d.IsSystem
    IsReadOnly = [bool]$d.IsReadOnly
    VolumeLabels = @($labels)
  }
}
@($out) | ConvertTo-Json -Depth 4 -Compress
`
	cmd := exec.CommandContext(ctx, "powershell.exe", "-NoLogo", "-NoProfile", "-NonInteractive", "-Command", script)
	out, err := cmd.Output()
	if err != nil {
		return nil, fmt.Errorf("query Windows disks failed: %w", err)
	}
	trimmed := strings.TrimSpace(string(out))
	if trimmed == "" || trimmed == "null" {
		return nil, nil
	}
	// PowerShell ConvertTo-Json returns an object rather than array for a single item.
	if strings.HasPrefix(trimmed, "{") {
		var single winDiskRecord
		if err := json.Unmarshal([]byte(trimmed), &single); err != nil {
			return nil, err
		}
		return []winDiskRecord{single}, nil
	}
	var list []winDiskRecord
	if err := json.Unmarshal([]byte(trimmed), &list); err != nil {
		return nil, err
	}
	return list, nil
}

func hasOscarBackupLabel(labels []string) bool {
	for _, l := range labels {
		if strings.EqualFold(strings.TrimSpace(l), "OSCAR_BACKUP") {
			return true
		}
	}
	return false
}

// ListSafeUSBDrives enumerates removable USB drives on Windows 11 while excluding boot/system/OSCAR_BACKUP disks.
func ListSafeUSBDrives(ctx context.Context) ([]DriveInfo, error) {
	records, err := queryWindowsDisks(ctx)
	if err != nil {
		return nil, err
	}
	var drives []DriveInfo
	for _, d := range records {
		if !strings.EqualFold(d.BusType, "USB") || d.IsBoot || d.IsSystem || d.Size < minDisplayUSBBytes {
			continue
		}
		if hasOscarBackupLabel(d.VolumeLabels) {
			continue
		}
		label := strings.TrimSpace(d.FriendlyName)
		if d.IsReadOnly {
			label = strings.TrimSpace(label + " [READ-ONLY / DLP BLOCKED]")
		}
		drives = append(drives, DriveInfo{
			ID:         strconv.Itoa(d.Number),
			Label:      label,
			SizeBytes:  d.Size,
			SizeHuman:  FormatBytesHuman(d.Size),
			Bus:        d.BusType,
			Serial:     strings.TrimSpace(d.SerialNumber),
			IsReadOnly: d.IsReadOnly,
		})
	}
	return drives, nil
}

// ValidateSafeUSBDevice validates a Windows physical disk number prior to GPT wipe/partitioning.
func ValidateSafeUSBDevice(ctx context.Context, targetDevice, profile string) (*DriveInfo, error) {
	cleaned := strings.TrimPrefix(strings.ToUpper(strings.TrimSpace(targetDevice)), `\\.\PHYSICALDRIVE`)
	num, err := strconv.Atoi(cleaned)
	if err != nil || num < 0 {
		return nil, fmt.Errorf("invalid Windows target disk number: %q", targetDevice)
	}
	records, err := queryWindowsDisks(ctx)
	if err != nil {
		return nil, err
	}
	var found *winDiskRecord
	for i := range records {
		if records[i].Number == num {
			found = &records[i]
			break
		}
	}
	if found == nil {
		return nil, fmt.Errorf("Windows disk %d not found", num)
	}
	if found.IsBoot || found.IsSystem {
		return nil, fmt.Errorf("refusing Windows boot/system disk %d", num)
	}
	if !strings.EqualFold(found.BusType, "USB") {
		return nil, fmt.Errorf("refusing non-USB Windows disk %d (BusType=%s)", num, found.BusType)
	}
	if hasOscarBackupLabel(found.VolumeLabels) {
		return nil, fmt.Errorf("refusing Windows disk %d because it contains an OSCAR_BACKUP volume", num)
	}
	if found.IsReadOnly {
		return nil, fmt.Errorf("Windows USB disk %d is read-only (hardware write-protect or corporate DLP policy)", num)
	}
	minBytes := uint64(minUSBBytesServer)
	minGiB := 8
	if profile == ProfileDesktop {
		minBytes = uint64(minUSBBytesDesktop)
		minGiB = 16
	}
	if found.Size < minBytes {
		return nil, fmt.Errorf("USB disk %d (%s) is smaller than %d GiB required for profile %s", num, FormatBytesHuman(found.Size), minGiB, profile)
	}
	if found.FriendlyName == "" {
		return nil, errors.New("unexpected empty disk friendly name")
	}
	return &DriveInfo{
		ID:        strconv.Itoa(found.Number),
		Label:     strings.TrimSpace(found.FriendlyName),
		SizeBytes: found.Size,
		SizeHuman: FormatBytesHuman(found.Size),
		Bus:       found.BusType,
		Serial:    strings.TrimSpace(found.SerialNumber),
	}, nil
}
