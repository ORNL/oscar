//go:build darwin

package imager

import (
	"context"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
)

func darwinAttachImage(ctx context.Context, mode, imgFile string) (string, error) {
	if exec.CommandContext(ctx, "diskutil", "image", "attach", "-h").Run() == nil {
		var args []string
		if mode == "iso" {
			args = []string{"image", "attach", "--readOnly", "--nobrowse", "--noMount", imgFile}
		} else {
			args = []string{"image", "attach", "--noMount", imgFile}
		}
		if out, err := exec.CommandContext(ctx, "diskutil", args...).Output(); err == nil {
			fields := strings.Fields(string(out))
			if len(fields) > 0 {
				return fields[0], nil
			}
		}
	}
	var args []string
	if mode == "iso" {
		args = []string{"attach", "-readonly", "-nobrowse", "-noverify", "-nomount", imgFile}
	} else {
		args = []string{"attach", "-imagekey", "diskimage-class=CRawDiskImage", "-nomount", imgFile}
	}
	out, err := exec.CommandContext(ctx, "hdiutil", args...).CombinedOutput()
	if err != nil {
		return "", fmt.Errorf("attach %s image failed: %v: %s", mode, err, strings.TrimSpace(string(out)))
	}
	fields := strings.Fields(string(out))
	if len(fields) == 0 {
		return "", fmt.Errorf("no device returned when attaching %s", imgFile)
	}
	return fields[0], nil
}

func darwinDetachImage(dev string) {
	if dev == "" {
		return
	}
	if exec.Command("diskutil", "eject", dev).Run() != nil {
		_ = exec.Command("hdiutil", "detach", "-force", dev).Run()
	}
}

func openUSBSession(ctx context.Context, spec USBSpec, sink ProgressSink) (*usbSession, error) {
	workDir, err := os.MkdirTemp("", "oscar-autoinstall-usb-*")
	if err != nil {
		return nil, err
	}
	isoMnt := filepath.Join(workDir, "mnt-iso")
	liveMnt := filepath.Join(workDir, "mnt-live")
	cidataMnt := filepath.Join(workDir, "mnt-cidata")
	mediaMnt := filepath.Join(workDir, "mnt-media")
	for _, d := range []string{isoMnt, liveMnt, cidataMnt, mediaMnt} {
		if err := os.MkdirAll(d, 0o755); err != nil {
			_ = os.RemoveAll(workDir)
			return nil, err
		}
	}

	var isoDev, imgDev, writeTarget, targetDesc string
	isoMounted := false
	liveMounted := false
	cidataMounted := false
	mediaMounted := false

	unmountPath := func(p string) {
		for _, junk := range []string{".Spotlight-V100", ".fseventsd", ".Trashes"} {
			_ = os.RemoveAll(filepath.Join(p, junk))
		}
		if exec.Command("diskutil", "unmount", p).Run() != nil {
			_ = exec.Command("umount", p).Run()
		}
	}

	cleanupAll := func(eject bool) error {
		_ = exec.Command("sync").Run()
		if mediaMounted {
			unmountPath(mediaMnt)
			mediaMounted = false
		}
		if cidataMounted {
			unmountPath(cidataMnt)
			cidataMounted = false
		}
		if liveMounted {
			unmountPath(liveMnt)
			liveMounted = false
		}
		if isoMounted {
			_ = exec.Command("umount", isoMnt).Run()
			isoMounted = false
		}
		if isoDev != "" {
			darwinDetachImage(isoDev)
			isoDev = ""
		}
		if imgDev != "" {
			darwinDetachImage(imgDev)
			imgDev = ""
		} else if eject && writeTarget != "" {
			_ = exec.Command("diskutil", "eject", writeTarget).Run()
		}
		_ = os.RemoveAll(workDir)
		return nil
	}

	fail := func(err error) (*usbSession, error) {
		_ = cleanupAll(false)
		return nil, err
	}

	isoDev, err = darwinAttachImage(ctx, "iso", spec.ISOPath)
	if err != nil {
		return fail(err)
	}
	if out, err := exec.CommandContext(ctx, "mount_cd9660", "-o", "rdonly", isoDev, isoMnt).CombinedOutput(); err != nil {
		return fail(fmt.Errorf("mount_cd9660 failed: %v: %s", err, strings.TrimSpace(string(out))))
	}
	isoMounted = true

	livePartGiB := 6
	if spec.Profile == ProfileDesktop {
		livePartGiB = 8
	}

	if spec.OutputImage != "" {
		sizeGiB := spec.ImageSizeGiB
		if spec.Profile == ProfileDesktop {
			if sizeGiB == 0 {
				sizeGiB = 16
			}
			if sizeGiB < 16 {
				return fail(fmt.Errorf("--image-size-gib must be >= 16 for desktop profile"))
			}
		} else {
			if sizeGiB == 0 {
				sizeGiB = 10
			}
			if sizeGiB < 8 {
				return fail(fmt.Errorf("--image-size-gib must be >= 8 for server profile"))
			}
		}
		_ = os.Remove(spec.OutputImage)
		f, err := os.Create(spec.OutputImage)
		if err != nil {
			return fail(err)
		}
		if err := f.Truncate(int64(sizeGiB) * 1024 * 1024 * 1024); err != nil {
			_ = f.Close()
			return fail(err)
		}
		_ = f.Close()
		imgDev, err = darwinAttachImage(ctx, "raw", spec.OutputImage)
		if err != nil {
			return fail(err)
		}
		writeTarget = imgDev
		targetDesc = spec.OutputImage
	} else {
		drive, err := ValidateSafeUSBDevice(ctx, spec.DeviceID, spec.Profile)
		if err != nil {
			return fail(err)
		}
		writeTarget = drive.ID
		targetDesc = fmt.Sprintf("%s (%s %s)", drive.ID, drive.SizeHuman, drive.Label)
	}

	emit(sink, ProgressEvent{
		PhaseIndex: 1, Phase: "partition", Percent: 22,
		Message: "Partitioning target on macOS (GPT: UBUNTU_LIVE FAT32 + CIDATA FAT32 + OSCAR_MEDIA ExFAT)...",
		LogLine: "Partitioning " + writeTarget + " via diskutil partitionDisk",
	})
	_ = exec.CommandContext(ctx, "diskutil", "unmountDisk", "force", writeTarget).Run()
	out, err := exec.CommandContext(ctx, "diskutil", "partitionDisk", writeTarget, "GPT",
		"FAT32", "UBUNTU_LIVE", fmt.Sprintf("%dG", livePartGiB),
		"FAT32", "CIDATA", "64M",
		"ExFAT", "OSCAR_MEDIA", "R",
	).CombinedOutput()
	if err != nil {
		return fail(fmt.Errorf("diskutil partitionDisk failed: %v: %s", err, strings.TrimSpace(string(out))))
	}
	_ = exec.CommandContext(ctx, "diskutil", "unmountDisk", "force", writeTarget).Run()

	pLive, pCidata, pMedia, err := LookupDarwinPartDevices(ctx, writeTarget)
	if err != nil {
		return fail(err)
	}

	if out, err := exec.CommandContext(ctx, "diskutil", "mount", "-mountPoint", liveMnt, pLive).CombinedOutput(); err != nil {
		return fail(fmt.Errorf("mount UBUNTU_LIVE failed: %v: %s", err, strings.TrimSpace(string(out))))
	}
	liveMounted = true
	if out, err := exec.CommandContext(ctx, "diskutil", "mount", "-mountPoint", cidataMnt, pCidata).CombinedOutput(); err != nil {
		return fail(fmt.Errorf("mount CIDATA failed: %v: %s", err, strings.TrimSpace(string(out))))
	}
	cidataMounted = true
	if out, err := exec.CommandContext(ctx, "diskutil", "mount", "-mountPoint", mediaMnt, pMedia).CombinedOutput(); err != nil {
		return fail(fmt.Errorf("mount OSCAR_MEDIA failed: %v: %s", err, strings.TrimSpace(string(out))))
	}
	mediaMounted = true

	return &usbSession{
		TargetDesc: targetDesc,
		ISOMount:   isoMnt,
		LiveMount:  liveMnt,
		CidataMnt:  cidataMnt,
		MediaMount: mediaMnt,
		UnmountISO: func() error {
			if isoMounted {
				isoMounted = false
				_ = exec.Command("umount", isoMnt).Run()
			}
			if isoDev != "" {
				darwinDetachImage(isoDev)
				isoDev = ""
			}
			return nil
		},
		Close: cleanupAll,
	}, nil
}
