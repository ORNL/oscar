package elevation

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"testing"

	"github.com/ORNL/oscar/oscar-ctl/pkg/imager"
)

func TestElevationProtocolSecurityAndTOCTOUDefense(t *testing.T) {
	tmp := t.TempDir()
	fakeISO := filepath.Join(tmp, "ubuntu.iso")
	if err := os.WriteFile(fakeISO, []byte("original-verified-iso-bytes"), 0o644); err != nil {
		t.Fatal(err)
	}
	isoSum := sha256.Sum256([]byte("original-verified-iso-bytes"))
	isoHex := hex.EncodeToString(isoSum[:])

	// 1. PrepareJob creates 0700 dir, 0600 files, zero plaintext secrets in job-spec.json
	job, err := PrepareJob(JobSpec{
		Kind:              JobKindUSBImage,
		ExpectedISOSHA256: isoHex,
		USB: &imager.USBSpec{
			Profile:      imager.ProfileServer,
			ISOPath:      fakeISO,
			OutputImage:  filepath.Join(tmp, "out.img"),
			ConfirmToken: imager.ConfirmEraseUSB,
		},
	}, map[string]string{
		"linux_pw": "UltraSecretLinux!2026",
		"luks_pw":  "UltraSecretLuks!2026",
	})
	if err != nil {
		t.Fatalf("PrepareJob failed: %v", err)
	}
	defer job.Scrub()

	rawSpec, _ := os.ReadFile(job.JobFile)
	if strings.Contains(string(rawSpec), "UltraSecretLinux!2026") || strings.Contains(string(rawSpec), "UltraSecretLuks!2026") {
		t.Fatal("job-spec.json MUST NEVER contain plaintext secrets")
	}

	// 2. Security validation passes on clean 0700/0600 job dir
	spec, jobDir, err := ValidateJobFileSecurity(job.JobFile)
	if err != nil {
		t.Fatalf("ValidateJobFileSecurity failed on valid job: %v", err)
	}
	if spec.Kind != JobKindUSBImage || jobDir != job.Dir {
		t.Fatalf("unexpected validated spec: %+v", spec)
	}

	// 3. TOCTOU defense: mutate fakeISO AFTER unprivileged verification; ExecuteJobFile MUST reject it!
	if err := os.WriteFile(fakeISO, []byte("tampered-malicious-iso-bytes"), 0o644); err != nil {
		t.Fatal(err)
	}
	err = ExecuteJobFile(context.Background(), job.JobFile, job.EventsFile)
	if err == nil || !strings.Contains(err.Error(), "TOCTOU SHA-256 mismatch") {
		t.Fatalf("expected TOCTOU SHA-256 mismatch error, got: %v", err)
	}
	// Secret files MUST have been scrubbed immediately by ExecuteJobFile's defer!
	for _, fname := range spec.SecretFiles {
		if _, statErr := os.Stat(filepath.Join(job.Dir, fname)); !os.IsNotExist(statErr) {
			t.Fatalf("expected secret file %s to be scrubbed on exit", fname)
		}
	}

	// 4. Redaction check on events.ndjson
	AppendEvent(job.EventsFile, EventRecord{LogLine: "password=LeakMePlease token:AlsoLeak"})
	evs, _ := ReadNewEvents(job.EventsFile, 0)
	foundRedacted := false
	for _, ev := range evs {
		if strings.Contains(ev.LogLine, "LeakMePlease") || strings.Contains(ev.LogLine, "AlsoLeak") {
			t.Fatalf("events.ndjson leaked secret: %q", ev.LogLine)
		}
		if strings.Contains(ev.LogLine, "password=[REDACTED]") {
			foundRedacted = true
		}
	}
	if !foundRedacted {
		t.Fatal("expected redacted log event in events.ndjson")
	}

	// 5. Group/world-accessible job directory, job file, and secret files must be rejected on POSIX
	if runtime.GOOS != "windows" {
		badJob, err := PrepareJob(JobSpec{Kind: JobKindUSBImage}, map[string]string{"wifi_pw": "SecretWiFi!2026"})
		if err != nil {
			t.Fatal(err)
		}
		defer badJob.Scrub()
		if err := os.Chmod(badJob.Dir, 0o755); err != nil {
			t.Fatal(err)
		}
		if _, _, err := ValidateJobFileSecurity(badJob.JobFile); err == nil {
			t.Fatal("expected group/world-readable (0755) job dir to be rejected")
		}
		if err := os.Chmod(badJob.Dir, 0o700); err != nil {
			t.Fatal(err)
		}
		if err := os.Chmod(badJob.JobFile, 0o644); err != nil {
			t.Fatal(err)
		}
		if _, _, err := ValidateJobFileSecurity(badJob.JobFile); err == nil {
			t.Fatal("expected group/world-readable (0644) job-spec.json to be rejected")
		}
		if err := os.Chmod(badJob.JobFile, 0o600); err != nil {
			t.Fatal(err)
		}
		if err := os.Chmod(filepath.Join(badJob.Dir, "secret-wifi_pw.txt"), 0o640); err != nil {
			t.Fatal(err)
		}
		if _, _, err := ValidateJobFileSecurity(badJob.JobFile); err == nil {
			t.Fatal("expected group-readable (0640) secret file to be rejected")
		}
	}

	// 6. JobKindMacOSDaemon prepares & validates cleanly
	dmJob, err := PrepareJob(JobSpec{
		Kind: JobKindMacOSDaemon,
		MacOSDaemon: &imager.MacOSDaemonSpec{
			ReleaseDir:  tmp,
			OwnerUser:   "operator",
			HardenPower: true,
		},
	}, nil)
	if err != nil {
		t.Fatalf("PrepareJob(JobKindMacOSDaemon) failed: %v", err)
	}
	defer dmJob.Scrub()
	dmSpec, _, err := ValidateJobFileSecurity(dmJob.JobFile)
	if err != nil {
		t.Fatalf("ValidateJobFileSecurity(JobKindMacOSDaemon) failed: %v", err)
	}
	if dmSpec.Kind != JobKindMacOSDaemon || dmSpec.MacOSDaemon == nil || dmSpec.MacOSDaemon.OwnerUser != "operator" || !dmSpec.MacOSDaemon.HardenPower {
		t.Fatalf("unexpected validated MacOSDaemon spec: %+v", dmSpec)
	}
}
