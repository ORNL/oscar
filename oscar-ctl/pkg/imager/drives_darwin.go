//go:build darwin

package imager

import (
	"bytes"
	"context"
	"encoding/xml"
	"errors"
	"fmt"
	"os/exec"
	"regexp"
	"strconv"
	"strings"
)

var macWholeDiskRe = regexp.MustCompile(`^/dev/r?disk[0-9]+$`)

// Minimal pure-Go Apple XML plist parser (zero third-party deps) for `diskutil list/info -plist`.
func parsePlistDict(data []byte) (map[string]any, error) {
	dec := xml.NewDecoder(bytes.NewReader(data))
	for {
		tok, err := dec.Token()
		if err != nil {
			return nil, err
		}
		if se, ok := tok.(xml.StartElement); ok && se.Name.Local == "dict" {
			return decodePlistDict(dec)
		}
	}
}

func decodePlistValue(dec *xml.Decoder, se xml.StartElement) (any, error) {
	switch se.Name.Local {
	case "dict":
		return decodePlistDict(dec)
	case "array":
		var out []any
		for {
			tok, err := dec.Token()
			if err != nil {
				return nil, err
			}
			switch t := tok.(type) {
			case xml.EndElement:
				if t.Name.Local == "array" {
					return out, nil
				}
			case xml.StartElement:
				v, err := decodePlistValue(dec, t)
				if err != nil {
					return nil, err
				}
				out = append(out, v)
			}
		}
	case "string":
		var s string
		if err := dec.DecodeElement(&s, &se); err != nil {
			return nil, err
		}
		return s, nil
	case "integer":
		var s string
		if err := dec.DecodeElement(&s, &se); err != nil {
			return nil, err
		}
		n, _ := strconv.ParseInt(strings.TrimSpace(s), 10, 64)
		return n, nil
	case "true":
		_ = dec.Skip()
		return true, nil
	case "false":
		_ = dec.Skip()
		return false, nil
	default:
		_ = dec.Skip()
		return nil, nil
	}
}

func decodePlistDict(dec *xml.Decoder) (map[string]any, error) {
	m := make(map[string]any)
	var curKey string
	for {
		tok, err := dec.Token()
		if err != nil {
			return nil, err
		}
		switch t := tok.(type) {
		case xml.EndElement:
			if t.Name.Local == "dict" {
				return m, nil
			}
		case xml.StartElement:
			if t.Name.Local == "key" {
				var k string
				if err := dec.DecodeElement(&k, &t); err != nil {
					return nil, err
				}
				curKey = k
			} else {
				v, err := decodePlistValue(dec, t)
				if err != nil {
					return nil, err
				}
				if curKey != "" {
					m[curKey] = v
					curKey = ""
				}
			}
		}
	}
}

func plistString(m map[string]any, key string) string {
	if v, ok := m[key].(string); ok {
		return strings.TrimSpace(v)
	}
	return ""
}

func plistBool(m map[string]any, key string, def bool) bool {
	if v, ok := m[key].(bool); ok {
		return v
	}
	return def
}

func plistUint64(m map[string]any, key string) uint64 {
	if v, ok := m[key].(int64); ok && v > 0 {
		return uint64(v)
	}
	return 0
}

func diskutilListPlist(ctx context.Context, extra ...string) (map[string]any, error) {
	args := append([]string{"list", "-plist"}, extra...)
	out, err := exec.CommandContext(ctx, "diskutil", args...).Output()
	if err != nil {
		return nil, err
	}
	return parsePlistDict(out)
}

func diskutilInfoPlist(ctx context.Context, dev string) (map[string]any, error) {
	out, err := exec.CommandContext(ctx, "diskutil", "info", "-plist", dev).Output()
	if err != nil {
		return nil, err
	}
	return parsePlistDict(out)
}

func darwinDiskProtectedReason(listDict map[string]any, diskID string) string {
	entries, _ := listDict["AllDisksAndPartitions"].([]any)
	for _, rawEntry := range entries {
		entry, _ := rawEntry.(map[string]any)
		if entry == nil || plistString(entry, "DeviceIdentifier") != diskID {
			continue
		}
		parts, _ := entry["Partitions"].([]any)
		for _, rawP := range parts {
			p, _ := rawP.(map[string]any)
			if p == nil {
				continue
			}
			if vn := plistString(p, "VolumeName"); isProtectedOscarLabel(vn) {
				return fmt.Sprintf("contains protected OSCAR volume %q", vn)
			}
			mp := plistString(p, "MountPoint")
			if mp == "/" || mp == "/System/Volumes/Data" {
				return "mounted macOS system volume " + mp
			}
		}
	}
	return ""
}

// ListSafeUSBDrives enumerates external physical non-backup drives on macOS via diskutil -plist.
func ListSafeUSBDrives(ctx context.Context) ([]DriveInfo, error) {
	dl, err := diskutilListPlist(ctx)
	if err != nil {
		return nil, fmt.Errorf("diskutil list failed: %w", err)
	}
	wholeDisks, _ := dl["WholeDisks"].([]any)
	var drives []DriveInfo
	for _, rawID := range wholeDisks {
		diskID, _ := rawID.(string)
		if diskID == "" {
			continue
		}
		dev := "/dev/" + diskID
		info, err := diskutilInfoPlist(ctx, dev)
		if err != nil {
			continue
		}
		if plistBool(info, "Internal", true) {
			continue
		}
		if plistString(info, "VirtualOrPhysical") == "Virtual" {
			continue
		}
		if _, hasAPFS := info["APFSPhysicalStores"]; hasAPFS {
			continue
		}
		if darwinDiskProtectedReason(dl, diskID) != "" {
			continue
		}
		sz := plistUint64(info, "TotalSize")
		if sz == 0 {
			sz = plistUint64(info, "Size")
		}
		if sz < minDisplayUSBBytes || sz >= maxCandidateUSBBytes {
			continue
		}
		label := plistString(info, "MediaName")
		if label == "" {
			label = plistString(info, "IORegistryEntryName")
		}
		if label == "" {
			label = diskID
		}
		bus := plistString(info, "BusProtocol")
		if bus == "" {
			bus = "USB"
		}
		drives = append(drives, DriveInfo{
			ID:         dev,
			Label:      label,
			SizeBytes:  sz,
			SizeHuman:  FormatBytesHuman(sz),
			Bus:        bus,
			IsReadOnly: !plistBool(info, "WritableMedia", true),
		})
	}
	return drives, nil
}

// ValidateSafeUSBDevice independently validates a macOS whole disk before destructive partitioning.
func ValidateSafeUSBDevice(ctx context.Context, targetDevice, profile string) (*DriveInfo, error) {
	if !macWholeDiskRe.MatchString(targetDevice) {
		return nil, fmt.Errorf("pass a whole macOS disk device such as /dev/disk4 (not a partition slice): %s", targetDevice)
	}
	clean := "/dev/" + strings.TrimPrefix(strings.TrimPrefix(targetDevice, "/dev/"), "r")
	diskID := strings.TrimPrefix(clean, "/dev/")

	info, err := diskutilInfoPlist(ctx, clean)
	if err != nil {
		return nil, fmt.Errorf("inspect macOS disk %s: %w", clean, err)
	}
	if !plistBool(info, "WholeDisk", false) {
		return nil, fmt.Errorf("%s is not a whole disk", clean)
	}
	if plistBool(info, "Internal", true) {
		return nil, fmt.Errorf("refusing internal macOS system disk: %s", clean)
	}
	if plistString(info, "VirtualOrPhysical") == "Virtual" {
		return nil, fmt.Errorf("refusing virtual macOS disk: %s", clean)
	}
	if _, hasAPFS := info["APFSPhysicalStores"]; hasAPFS {
		return nil, fmt.Errorf("refusing synthesized APFS container disk: %s", clean)
	}
	dl, err := diskutilListPlist(ctx, clean)
	if err != nil {
		return nil, err
	}
	if reason := darwinDiskProtectedReason(dl, diskID); reason != "" {
		return nil, fmt.Errorf("refusing protected disk %s (%s)", clean, reason)
	}
	if !plistBool(info, "WritableMedia", true) {
		return nil, fmt.Errorf("disk %s is read-only", clean)
	}

	minBytes, retailGB := requiredUSBBytes(profile)
	sz := plistUint64(info, "TotalSize")
	if sz < minBytes {
		return nil, fmt.Errorf("USB drive %s (%s) is smaller than the %d GB (%s minimum) required for profile %s", clean, FormatBytesHuman(sz), retailGB, FormatBytesHuman(minBytes), profile)
	}
	label := plistString(info, "MediaName")
	if label == "" {
		label = diskID
	}
	return &DriveInfo{
		ID:        clean,
		Label:     label,
		SizeBytes: sz,
		SizeHuman: FormatBytesHuman(sz),
		Bus:       plistString(info, "BusProtocol"),
	}, nil
}

// LookupDarwinPartDevices resolves UBUNTU_LIVE, CIDATA, and OSCAR_MEDIA device slices on dev via diskutil -plist.
func LookupDarwinPartDevices(ctx context.Context, dev string) (liveDev, cidataDev, mediaDev string, err error) {
	dl, err := diskutilListPlist(ctx, dev)
	if err != nil {
		return "", "", "", err
	}
	entries, _ := dl["AllDisksAndPartitions"].([]any)
	for _, rawEntry := range entries {
		entry, _ := rawEntry.(map[string]any)
		if entry == nil {
			continue
		}
		parts, _ := entry["Partitions"].([]any)
		for _, rawP := range parts {
			p, _ := rawP.(map[string]any)
			if p == nil {
				continue
			}
			vn := strings.ToUpper(plistString(p, "VolumeName"))
			id := plistString(p, "DeviceIdentifier")
			if id == "" {
				continue
			}
			switch vn {
			case "UBUNTU_LIVE":
				liveDev = "/dev/" + id
			case "CIDATA":
				cidataDev = "/dev/" + id
			case "OSCAR_MEDIA":
				mediaDev = "/dev/" + id
			}
		}
	}
	if liveDev == "" || cidataDev == "" || mediaDev == "" {
		return "", "", "", errors.New("expected UBUNTU_LIVE, CIDATA, and OSCAR_MEDIA partitions not found after diskutil partitionDisk")
	}
	return liveDev, cidataDev, mediaDev, nil
}
