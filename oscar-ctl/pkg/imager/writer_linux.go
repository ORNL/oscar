//go:build linux

package imager

import (
	"context"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"time"
)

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

	var loopDev string
	var physicalDev string
	isoMounted := false
	liveMounted := false
	cidataMounted := false
	mediaMounted := false

	cleanupAll := func(eject bool) error {
		_ = exec.Command("sync").Run()
		if mediaMounted {
			_ = exec.Command("umount", mediaMnt).Run()
			mediaMounted = false
		}
		if cidataMounted {
			_ = exec.Command("umount", cidataMnt).Run()
			cidataMounted = false
		}
		if liveMounted {
			_ = exec.Command("umount", liveMnt).Run()
			liveMounted = false
		}
		if isoMounted {
			_ = exec.Command("umount", isoMnt).Run()
			isoMounted = false
		}
		if loopDev != "" {
			_ = exec.Command("losetup", "-d", loopDev).Run()
			loopDev = ""
		}
		_ = exec.Command("sync").Run()
		if eject && loopDev == "" && physicalDev != "" {
			// Best-effort safe power-off/eject for physical USB sticks only.
			if udisksctl, err := exec.LookPath("udisksctl"); err == nil {
				_ = exec.Command(udisksctl, "power-off", "-b", physicalDev).Run()
			} else if ejectBin, err := exec.LookPath("eject"); err == nil {
				_ = exec.Command(ejectBin, physicalDev).Run()
			}
		}
		_ = os.RemoveAll(workDir)
		return nil
	}

	fail := func(err error) (*usbSession, error) {
		_ = cleanupAll(false)
		return nil, err
	}

	// Mount ISO read-only
	if out, err := exec.CommandContext(ctx, "mount", "-o", "loop,ro", spec.ISOPath, isoMnt).CombinedOutput(); err != nil {
		return fail(fmt.Errorf("mount ISO read-only failed: %v: %s", err, strings.TrimSpace(string(out))))
	}
	isoMounted = true

	livePartGiB := 6
	if spec.Profile == ProfileDesktop {
		livePartGiB = 8
	}

	var pLive, pCidata, pMedia, targetDesc string

	if spec.OutputImage != "" {
		sizeGiB := spec.ImageSizeGiB
		if spec.Profile == ProfileDesktop {
			if sizeGiB == 0 {
				sizeGiB = 16
			}
			if sizeGiB < 16 {
				return fail(fmt.Errorf("--image-size-gib must be >= 16 for desktop profile (got %d)", sizeGiB))
			}
		} else {
			if sizeGiB == 0 {
				sizeGiB = 10
			}
			if sizeGiB < 8 {
				return fail(fmt.Errorf("--image-size-gib must be >= 8 for server profile (got %d)", sizeGiB))
			}
		}
		if err := os.MkdirAll(filepath.Dir(spec.OutputImage), 0o755); err != nil {
			return fail(err)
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
		if err := f.Close(); err != nil {
			return fail(err)
		}

		emit(sink, ProgressEvent{
			PhaseIndex: 1, Phase: "partition", Percent: 20,
			Message: fmt.Sprintf("Partitioning %d GiB UEFI Secure Boot GPT image...", sizeGiB),
			LogLine: fmt.Sprintf("Partitioning %s (UBUNTU_LIVE %d GiB, CIDATA 64 MiB, OSCAR_MEDIA)", spec.OutputImage, livePartGiB),
		})
		if err := partitionGPTLinux(ctx, spec.OutputImage, livePartGiB); err != nil {
			return fail(err)
		}
		out, err := exec.CommandContext(ctx, "losetup", "--find", "--show", "--partscan", spec.OutputImage).CombinedOutput()
		if err != nil {
			return fail(fmt.Errorf("losetup failed: %v: %s", err, strings.TrimSpace(string(out))))
		}
		loopDev = strings.TrimSpace(string(out))
		_ = exec.CommandContext(ctx, "udevadm", "settle").Run()
		pLive = loopDev + "p1"
		pCidata = loopDev + "p2"
		pMedia = loopDev + "p3"
		targetDesc = spec.OutputImage
	} else {
		drive, err := ValidateSafeUSBDevice(ctx, spec.DeviceID, spec.Profile)
		if err != nil {
			return fail(err)
		}
		physicalDev = drive.ID
		targetDesc = fmt.Sprintf("%s (%s %s)", drive.ID, drive.SizeHuman, drive.Label)

		// Unmount any mounted child partitions on target drive
		if out, err := exec.CommandContext(ctx, "lsblk", "-lnpo", "NAME", drive.ID).Output(); err == nil {
			lines := strings.Split(strings.TrimSpace(string(out)), "\n")
			for _, part := range lines[1:] {
				part = strings.TrimSpace(part)
				if part != "" {
					_ = exec.CommandContext(ctx, "umount", part).Run()
				}
			}
		}

		emit(sink, ProgressEvent{
			PhaseIndex: 1, Phase: "partition", Percent: 20,
			Message: "Partitioning USB drive with UEFI Secure Boot GPT layout...",
			LogLine: fmt.Sprintf("Partitioning %s (UBUNTU_LIVE %d GiB, CIDATA 64 MiB, OSCAR_MEDIA)", drive.ID, livePartGiB),
		})
		if err := partitionGPTLinux(ctx, drive.ID, livePartGiB); err != nil {
			return fail(err)
		}
		_ = exec.CommandContext(ctx, "partprobe", drive.ID).Run()
		_ = exec.CommandContext(ctx, "udevadm", "settle").Run()

		last := drive.ID[len(drive.ID)-1]
		if last >= '0' && last <= '9' {
			pLive = drive.ID + "p1"
			pCidata = drive.ID + "p2"
			pMedia = drive.ID + "p3"
		} else {
			pLive = drive.ID + "1"
			pCidata = drive.ID + "2"
			pMedia = drive.ID + "3"
		}
	}

	// Wait up to 10s for kernel partition device nodes
	if err := waitForBlockNodes(ctx, pLive, pCidata, pMedia); err != nil {
		return fail(err)
	}

	emit(sink, ProgressEvent{
		PhaseIndex: 1, Phase: "format", Percent: 26,
		Message: "Formatting UBUNTU_LIVE (FAT32), CIDATA (FAT32), and OSCAR_MEDIA (exFAT)...",
		LogLine: "Formatting partitions...",
	})
	if out, err := exec.CommandContext(ctx, "mkfs.vfat", "-F", "32", "-n", "UBUNTU_LIVE", pLive).CombinedOutput(); err != nil {
		return fail(fmt.Errorf("mkfs.vfat UBUNTU_LIVE failed: %v: %s", err, strings.TrimSpace(string(out))))
	}
	if out, err := exec.CommandContext(ctx, "mkfs.vfat", "-F", "32", "-n", "CIDATA", pCidata).CombinedOutput(); err != nil {
		return fail(fmt.Errorf("mkfs.vfat CIDATA failed: %v: %s", err, strings.TrimSpace(string(out))))
	}
	if _, err := exec.LookPath("mkfs.exfat"); err == nil {
		if out, err := exec.CommandContext(ctx, "mkfs.exfat", "-L", "OSCAR_MEDIA", pMedia).CombinedOutput(); err != nil {
			return fail(fmt.Errorf("mkfs.exfat OSCAR_MEDIA failed: %v: %s", err, strings.TrimSpace(string(out))))
		}
	} else if _, err := exec.LookPath("mkfs.ntfs"); err == nil {
		if out, err := exec.CommandContext(ctx, "mkfs.ntfs", "-f", "-Q", "-L", "OSCAR_MEDIA", pMedia).CombinedOutput(); err != nil {
			return fail(fmt.Errorf("mkfs.ntfs OSCAR_MEDIA failed: %v: %s", err, strings.TrimSpace(string(out))))
		}
	} else {
		if out, err := exec.CommandContext(ctx, "mkfs.ext4", "-F", "-L", "OSCAR_MEDIA", pMedia).CombinedOutput(); err != nil {
			return fail(fmt.Errorf("mkfs.ext4 OSCAR_MEDIA failed: %v: %s", err, strings.TrimSpace(string(out))))
		}
	}

	if out, err := exec.CommandContext(ctx, "mount", pLive, liveMnt).CombinedOutput(); err != nil {
		return fail(fmt.Errorf("mount UBUNTU_LIVE failed: %v: %s", err, strings.TrimSpace(string(out))))
	}
	liveMounted = true
	if out, err := exec.CommandContext(ctx, "mount", pCidata, cidataMnt).CombinedOutput(); err != nil {
		return fail(fmt.Errorf("mount CIDATA failed: %v: %s", err, strings.TrimSpace(string(out))))
	}
	cidataMounted = true
	if out, err := exec.CommandContext(ctx, "mount", pMedia, mediaMnt).CombinedOutput(); err != nil {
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
				return exec.Command("umount", isoMnt).Run()
			}
			return nil
		},
		Close: cleanupAll,
	}, nil
}

func partitionGPTLinux(ctx context.Context, target string, livePartGiB int) error {
	if out, err := exec.CommandContext(ctx, "sgdisk", "--zap-all", target).CombinedOutput(); err != nil {
		return fmt.Errorf("sgdisk --zap-all failed: %v: %s", err, strings.TrimSpace(string(out)))
	}
	if out, err := exec.CommandContext(ctx, "sgdisk", "-o", target).CombinedOutput(); err != nil {
		return fmt.Errorf("sgdisk -o failed: %v: %s", err, strings.TrimSpace(string(out)))
	}
	args := []string{
		"-n", fmt.Sprintf("1:0:+%dG", livePartGiB), "-t", "1:EF00", "-c", "1:UBUNTU_LIVE",
		"-n", "2:0:+64M", "-t", "2:0700", "-c", "2:CIDATA",
		"-n", "3:0:0", "-t", "3:0700", "-c", "3:OSCAR_MEDIA",
		target,
	}
	if out, err := exec.CommandContext(ctx, "sgdisk", args...).CombinedOutput(); err != nil {
		return fmt.Errorf("sgdisk create partitions failed: %v: %s", err, strings.TrimSpace(string(out)))
	}
	return nil
}

func waitForBlockNodes(ctx context.Context, nodes ...string) error {
	deadline := time.Now().Add(10 * time.Second)
	for {
		allReady := true
		for _, n := range nodes {
			fi, err := os.Stat(n)
			if err != nil || fi.Mode()&os.ModeDevice == 0 {
				allReady = false
				break
			}
		}
		if allReady {
			return nil
		}
		if time.Now().After(deadline) {
			return fmt.Errorf("expected partition device nodes did not appear: %v", nodes)
		}
		select {
		case <-ctx.Done():
			return ctx.Err()
		case <-time.After(300 * time.Millisecond):
		}
	}
}
