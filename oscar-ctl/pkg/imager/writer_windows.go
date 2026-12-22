//go:build windows

package imager

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
)

type winMountLayout struct {
	ISORoot     string `json:"ISORoot"`
	DiskNumber  int    `json:"DiskNumber"`
	LiveRoot    string `json:"LiveRoot"`
	CidataRoot  string `json:"CidataRoot"`
	MediaRoot   string `json:"MediaRoot"`
	VHDPath     string `json:"VHDPath"`
}

func openUSBSession(ctx context.Context, spec USBSpec, sink ProgressSink) (*usbSession, error) {
	livePartGiB := 6
	if spec.Profile == ProfileDesktop {
		livePartGiB = 8
	}

	var targetDiskNum string
	var vhdPath string
	var sizeGiB int
	var targetDesc string

	if spec.OutputImage != "" {
		vhdPath = spec.OutputImage
		sizeGiB = spec.ImageSizeGiB
		if spec.Profile == ProfileDesktop {
			if sizeGiB == 0 {
				sizeGiB = 16
			}
			if sizeGiB < 16 {
				return nil, fmt.Errorf("--image-size-gib must be >= 16 for desktop profile")
			}
		} else {
			if sizeGiB == 0 {
				sizeGiB = 10
			}
			if sizeGiB < 8 {
				return nil, fmt.Errorf("--image-size-gib must be >= 8 for server profile")
			}
		}
		targetDesc = vhdPath
	} else {
		drive, err := ValidateSafeUSBDevice(ctx, spec.DeviceID, spec.Profile)
		if err != nil {
			return nil, err
		}
		targetDiskNum = drive.ID
		targetDesc = fmt.Sprintf("Disk %s (%s %s)", drive.ID, drive.SizeHuman, drive.Label)
	}

	emit(sink, ProgressEvent{
		PhaseIndex: 1, Phase: "partition", Percent: 20,
		Message: "Mounting ISO and partitioning GPT target (UBUNTU_LIVE FAT32 + CIDATA FAT32 + OSCAR_MEDIA exFAT)...",
		LogLine: "Partitioning Windows target: " + targetDesc,
	})

	// Pass all paths strictly via environment variables (zero string-interpolation injection!).
	psScript := `
$ErrorActionPreference = 'Stop'
$isoPath = $env:OSCAR_IMAGER_ISO_PATH
$vhdPath = $env:OSCAR_IMAGER_VHD_PATH
$diskNumStr = $env:OSCAR_IMAGER_DISK_NUM
$liveGiB = [int64]$env:OSCAR_IMAGER_LIVE_GIB
$imgGiB = [int64]$env:OSCAR_IMAGER_IMG_GIB

$isoImg = Mount-DiskImage -ImagePath $isoPath -PassThru
$isoVol = $isoImg | Get-Volume | Select-Object -First 1
if (-not $isoVol -or -not $isoVol.DriveLetter) { throw "Failed to mount ISO drive letter." }
$isoRoot = "$($isoVol.DriveLetter):\"

$diskNum = -1
if ($vhdPath) {
  if (Test-Path -LiteralPath $vhdPath) { Remove-Item -LiteralPath $vhdPath -Force }
  $vhd = New-VHD -Path $vhdPath -SizeBytes ($imgGiB * 1GB) -Dynamic
  $mountedVhd = Mount-VHD -Path $vhdPath -PassThru
  $diskNum = [int]$mountedVhd.Number
} else {
  $diskNum = [int]$diskNumStr
  $d = Get-Disk -Number $diskNum
  if ($d.IsBoot -or $d.IsSystem -or $d.BusType -ne 'USB') { throw "Refused unsafe Windows disk $diskNum." }
  Clear-Disk -Number $diskNum -RemoveData -RemoveOEM -Confirm:$false -ErrorAction SilentlyContinue
}

$diskObj = Get-Disk -Number $diskNum
if ($diskObj.PartitionStyle -eq 'RAW') {
  Initialize-Disk -Number $diskNum -PartitionStyle GPT | Out-Null
} elseif ($diskObj.PartitionStyle -ne 'GPT') {
  Set-Disk -Number $diskNum -PartitionStyle GPT | Out-Null
}
$pLive = New-Partition -DiskNumber $diskNum -Size ($liveGiB * 1GB) -AssignDriveLetter
Format-Volume -Partition $pLive -FileSystem FAT32 -NewFileSystemLabel 'UBUNTU_LIVE' -Confirm:$false | Out-Null

$pCidata = New-Partition -DiskNumber $diskNum -Size 64MB -AssignDriveLetter
Format-Volume -Partition $pCidata -FileSystem FAT32 -NewFileSystemLabel 'CIDATA' -Confirm:$false | Out-Null

$pMedia = New-Partition -DiskNumber $diskNum -UseMaximumSize -AssignDriveLetter
Format-Volume -Partition $pMedia -FileSystem exFAT -NewFileSystemLabel 'OSCAR_MEDIA' -Confirm:$false | Out-Null

[pscustomobject]@{
  ISORoot = $isoRoot
  DiskNumber = $diskNum
  LiveRoot = "$($pLive.DriveLetter):\"
  CidataRoot = "$($pCidata.DriveLetter):\"
  MediaRoot = "$($pMedia.DriveLetter):\"
  VHDPath = $vhdPath
} | ConvertTo-Json -Compress
`
	cmd := exec.CommandContext(ctx, "powershell.exe", "-NoLogo", "-NoProfile", "-NonInteractive", "-Command", psScript)
	cmd.Env = append(os.Environ(),
		"OSCAR_IMAGER_ISO_PATH="+spec.ISOPath,
		"OSCAR_IMAGER_VHD_PATH="+vhdPath,
		"OSCAR_IMAGER_DISK_NUM="+targetDiskNum,
		fmt.Sprintf("OSCAR_IMAGER_LIVE_GIB=%d", livePartGiB),
		fmt.Sprintf("OSCAR_IMAGER_IMG_GIB=%d", sizeGiB),
	)
	var stderr bytes.Buffer
	cmd.Stderr = &stderr
	out, err := cmd.Output()
	if err != nil {
		errDetail := strings.TrimSpace(stderr.String())
		if errDetail == "" {
			errDetail = strings.TrimSpace(string(out))
		}
		return nil, fmt.Errorf("Windows GPT partition/mount failed: %v: %s", err, errDetail)
	}
	var layout winMountLayout
	if err := json.Unmarshal(bytes.TrimSpace(out), &layout); err != nil {
		return nil, fmt.Errorf("parse Windows partition layout JSON: %w (raw=%s, stderr=%s)", err, strings.TrimSpace(string(out)), strings.TrimSpace(stderr.String()))
	}

	isoMounted := true
	unmountISO := func() error {
		if !isoMounted {
			return nil
		}
		isoMounted = false
		c := exec.Command("powershell.exe", "-NoLogo", "-NoProfile", "-NonInteractive", "-Command",
			"Dismount-DiskImage -ImagePath $env:OSCAR_IMAGER_ISO_PATH -ErrorAction SilentlyContinue | Out-Null")
		c.Env = append(os.Environ(), "OSCAR_IMAGER_ISO_PATH="+spec.ISOPath)
		return c.Run()
	}

	closeFn := func(eject bool) error {
		_ = unmountISO()
		flushScript := `
foreach ($d in @($env:OSCAR_IMAGER_LIVE, $env:OSCAR_IMAGER_CIDATA, $env:OSCAR_IMAGER_MEDIA)) {
  if ($d) { Write-VolumeCache -DriveLetter $d.Substring(0,1) -ErrorAction SilentlyContinue }
}
if ($env:OSCAR_IMAGER_VHD_PATH) {
  Dismount-VHD -Path $env:OSCAR_IMAGER_VHD_PATH -ErrorAction SilentlyContinue | Out-Null
}
`
		c := exec.Command("powershell.exe", "-NoLogo", "-NoProfile", "-NonInteractive", "-Command", flushScript)
		c.Env = append(os.Environ(),
			"OSCAR_IMAGER_LIVE="+filepath.Clean(layout.LiveRoot),
			"OSCAR_IMAGER_CIDATA="+filepath.Clean(layout.CidataRoot),
			"OSCAR_IMAGER_MEDIA="+filepath.Clean(layout.MediaRoot),
			"OSCAR_IMAGER_VHD_PATH="+layout.VHDPath,
		)
		return c.Run()
	}

	return &usbSession{
		TargetDesc: targetDesc,
		ISOMount:   layout.ISORoot,
		LiveMount:  layout.LiveRoot,
		CidataMnt:  layout.CidataRoot,
		MediaMount: layout.MediaRoot,
		UnmountISO: unmountISO,
		Close:      closeFn,
	}, nil
}
