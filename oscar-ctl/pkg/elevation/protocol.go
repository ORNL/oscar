package elevation

import (
	"bufio"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"time"

	"github.com/ORNL/oscar/oscar-ctl/pkg/bundle"
	"github.com/ORNL/oscar/oscar-ctl/pkg/crypto"
	"github.com/ORNL/oscar/oscar-ctl/pkg/imager"
)

const (
	JobKindUSBImage     = "usb-image"
	JobKindLocalInstall = "local-install"
	JobKindMacOSDaemon  = "macos-install-daemon"
	ProtocolVersion     = 1
)

// JobSpec is written by the unprivileged OSCAR Imager GUI to a 0700/owner-only directory
// and independently verified + executed by the elevated signed `oscar-ctl internal-exec` helper.
// Plaintext secrets are NEVER serialized into JobSpec or passed on argv; they reside in
// separate 0600 files referenced by SecretFiles inside the same 0700 directory.
type JobSpec struct {
	Version int    `json:"version"`
	Kind    string `json:"kind"` // "usb-image" | "local-install"

	// TOCTOU integrity anchors: the elevated helper independently re-verifies these hashes
	// and Ed25519 signatures before trusting any file staged by the unprivileged GUI.
	ExpectedISOSHA256      string `json:"expectedIsoSha256,omitempty"`
	ExpectedBundleSHA256   string `json:"expectedBundleSha256,omitempty"`
	ExpectedBundleSigPath  string `json:"expectedBundleSigPath,omitempty"`
	ExpectedArchiveSHA256  string `json:"expectedArchiveSha256,omitempty"`
	ExpectedArchiveSigPath string `json:"expectedArchiveSigPath,omitempty"`
	PubKeyPEMPath          string `json:"pubKeyPemPath,omitempty"`

	// SecretFiles maps logical secret keys ("linux_pw", "operator_pw", "oscar_pw", "luks_pw", "wifi_pw")
	// to filenames strictly inside the job directory (basename only — never paths with separators!).
	SecretFiles map[string]string `json:"secretFiles,omitempty"`

	USB          *imager.USBSpec          `json:"usb,omitempty"`
	LocalInstall *imager.LocalInstallSpec `json:"localInstall,omitempty"`
	MacOSDaemon  *imager.MacOSDaemonSpec  `json:"macosDaemon,omitempty"`
}

// EventRecord is one JSON-lines record appended to events.ndjson by the elevated helper.
type EventRecord struct {
	Timestamp  string                     `json:"timestamp"`
	PhaseIndex int                        `json:"phaseIndex"`
	Phase      string                     `json:"phase"`
	Percent    int                        `json:"percent"`
	Message    string                     `json:"message,omitempty"`
	Metrics    string                     `json:"metrics,omitempty"`
	LogLine    string                     `json:"logLine,omitempty"`
	Done       bool                       `json:"done,omitempty"`
	Error      string                     `json:"error,omitempty"`
	USBResult  *imager.BuildResult        `json:"usbResult,omitempty"`
	LocalRes   *imager.LocalInstallResult `json:"localResult,omitempty"`
}

// PreparedJob holds handles to the 0700 job staging directory. Always call Scrub() in defer.
type PreparedJob struct {
	Dir        string
	JobFile    string
	EventsFile string
}

// PrepareJob creates an owner-only 0700 staging directory, writes 0600 secret files and job-spec.json,
// and prepares an empty events.ndjson file for real-time redacted progress streaming across UAC/pkexec.
func PrepareJob(spec JobSpec, secrets map[string]string) (*PreparedJob, error) {
	if spec.Kind != JobKindUSBImage && spec.Kind != JobKindLocalInstall && spec.Kind != JobKindMacOSDaemon {
		return nil, fmt.Errorf("unsupported job kind %q", spec.Kind)
	}
	spec.Version = ProtocolVersion

	dir, err := os.MkdirTemp("", "oscar-elev-job-*")
	if err != nil {
		return nil, err
	}
	if err := os.Chmod(dir, 0o700); err != nil {
		_ = os.RemoveAll(dir)
		return nil, err
	}
	pj := &PreparedJob{
		Dir:        dir,
		JobFile:    filepath.Join(dir, "job-spec.json"),
		EventsFile: filepath.Join(dir, "events.ndjson"),
	}

	if len(secrets) > 0 {
		spec.SecretFiles = make(map[string]string, len(secrets))
		for k, v := range secrets {
			if v == "" {
				continue
			}
			safeKey := sanitizeSecretKey(k)
			if safeKey == "" {
				pj.Scrub()
				return nil, fmt.Errorf("invalid secret key name: %q", k)
			}
			fname := "secret-" + safeKey + ".txt"
			if err := writePrivateFile(filepath.Join(dir, fname), []byte(v+"\n"), 0o600); err != nil {
				pj.Scrub()
				return nil, err
			}
			spec.SecretFiles[safeKey] = fname
		}
	}

	rawSpec, err := json.MarshalIndent(spec, "", "  ")
	if err != nil {
		pj.Scrub()
		return nil, err
	}
	if err := writePrivateFile(pj.JobFile, rawSpec, 0o600); err != nil {
		pj.Scrub()
		return nil, err
	}
	if err := writePrivateFile(pj.EventsFile, nil, 0o600); err != nil {
		pj.Scrub()
		return nil, err
	}
	return pj, nil
}

// Scrub zero-overwrites every secret and job file before deleting the temporary directory.
func (p *PreparedJob) Scrub() {
	if p == nil || p.Dir == "" {
		return
	}
	_ = crypto.ScrubAndRemoveDir(p.Dir)
}

// ValidateJobFileSecurity enforces symlink/reparse rejection and strict directory/file permissions
// inside the elevated `oscar-ctl internal-exec` process before trusting any field in job-spec.json.
func ValidateJobFileSecurity(jobFilePath string) (*JobSpec, string, error) {
	if strings.TrimSpace(jobFilePath) == "" {
		return nil, "", errors.New("--job-file is required")
	}
	absJob, err := filepath.Abs(jobFilePath)
	if err != nil {
		return nil, "", err
	}
	if err := bundle.AssertNoSymlinkComponents(absJob); err != nil {
		return nil, "", fmt.Errorf("unsafe job file path: %w", err)
	}
	jobDir := filepath.Dir(absJob)

	fiDir, err := os.Lstat(jobDir)
	if err != nil || !fiDir.IsDir() {
		return nil, "", errors.New("job directory missing or invalid")
	}
	fiFile, err := os.Lstat(absJob)
	if err != nil || !fiFile.Mode().IsRegular() {
		return nil, "", errors.New("job file is not a regular file")
	}
	if runtime.GOOS != "windows" {
		if fiDir.Mode().Perm()&0o077 != 0 {
			return nil, "", fmt.Errorf("refusing group/world-accessible job directory %s (%04o; require 0700)", jobDir, fiDir.Mode().Perm())
		}
		if fiFile.Mode().Perm()&0o077 != 0 {
			return nil, "", fmt.Errorf("refusing group/world-accessible job file %s (%04o; require 0600)", absJob, fiFile.Mode().Perm())
		}
	}

	raw, err := os.ReadFile(absJob)
	if err != nil {
		return nil, "", err
	}
	var spec JobSpec
	if err := json.Unmarshal(raw, &spec); err != nil {
		return nil, "", fmt.Errorf("parse job-spec.json: %w", err)
	}
	if spec.Version != ProtocolVersion {
		return nil, "", fmt.Errorf("unsupported elevation protocol version %d", spec.Version)
	}
	for key, fname := range spec.SecretFiles {
		if fname == "" || strings.ContainsAny(fname, `/\`) || fname != filepath.Base(fname) || fname == "." || fname == ".." {
			return nil, "", fmt.Errorf("rejected unsafe secret filename for %q: %q", key, fname)
		}
		secPath := filepath.Join(jobDir, fname)
		if err := bundle.AssertNoSymlinkComponents(secPath); err != nil {
			return nil, "", fmt.Errorf("unsafe secret file %q: %w", key, err)
		}
		sfi, err := os.Lstat(secPath)
		if err != nil || !sfi.Mode().IsRegular() {
			return nil, "", fmt.Errorf("secret file %q is not a regular file", key)
		}
		if runtime.GOOS != "windows" && sfi.Mode().Perm()&0o077 != 0 {
			return nil, "", fmt.Errorf("refusing group/world-accessible secret file %q (%04o; require 0600)", key, sfi.Mode().Perm())
		}
	}
	return &spec, jobDir, nil
}

// ResolveAdjacentHelper deterministically locates the signed `oscar-ctl` helper relative to
// the running executable (never using untrusted $PATH, rejecting symlinks).
func ResolveAdjacentHelper() (string, error) {
	if override := strings.TrimSpace(os.Getenv("OSCAR_CTL_HELPER_PATH")); override != "" {
		return verifyHelperBinary(override)
	}
	exe, err := os.Executable()
	if err != nil {
		return "", err
	}
	realExe, err := filepath.EvalSymlinks(exe)
	if err != nil {
		return "", err
	}
	exeDir := filepath.Dir(realExe)

	var candidates []string
	switch runtime.GOOS {
	case "windows":
		candidates = []string{
			filepath.Join(exeDir, "oscar-ctl.exe"),
		}
	case "darwin":
		// Inside OSCAR Imager.app/Contents/MacOS/OSCAR Imager -> ../Helpers/oscar-ctl
		candidates = []string{
			filepath.Clean(filepath.Join(exeDir, "..", "Helpers", "oscar-ctl")),
			filepath.Join(exeDir, "oscar-ctl"),
		}
	default:
		// Installed .deb path matched by org.ornl.oscar.ctl.policy first, then sibling dev/AppImage path
		candidates = []string{
			"/usr/lib/oscar-imager/oscar-ctl",
			filepath.Join(exeDir, "oscar-ctl"),
			filepath.Clean(filepath.Join(exeDir, "..", "lib", "oscar-imager", "oscar-ctl")),
		}
	}

	for _, c := range candidates {
		if verified, err := verifyHelperBinary(c); err == nil {
			return verified, nil
		}
	}
	return "", fmt.Errorf("could not locate signed adjacent oscar-ctl helper (checked %v)", candidates)
}

func verifyHelperBinary(p string) (string, error) {
	abs, err := filepath.Abs(p)
	if err != nil {
		return "", err
	}
	if err := bundle.AssertNoSymlinkComponents(abs); err != nil {
		return "", err
	}
	fi, err := os.Lstat(abs)
	if err != nil || !fi.Mode().IsRegular() {
		return "", fmt.Errorf("helper is not a regular file: %s", abs)
	}
	if runtime.GOOS != "windows" && fi.Mode().Perm()&0o111 == 0 {
		return "", fmt.Errorf("helper is not executable: %s", abs)
	}
	return abs, nil
}

// AppendEvent appends one redacted EventRecord line to events.ndjson.
func AppendEvent(eventsFile string, rec EventRecord) {
	if eventsFile == "" {
		return
	}
	if rec.Timestamp == "" {
		rec.Timestamp = time.Now().UTC().Format(time.RFC3339Nano)
	}
	if rec.LogLine != "" {
		rec.LogLine = imager.RedactLogLine(rec.LogLine)
	}
	if rec.Error != "" {
		rec.Error = imager.RedactLogLine(rec.Error)
	}
	raw, err := json.Marshal(rec)
	if err != nil {
		return
	}
	f, err := os.OpenFile(eventsFile, os.O_WRONLY|os.O_CREATE|os.O_APPEND, 0o600)
	if err != nil {
		return
	}
	_, _ = f.Write(append(raw, '\n'))
	_ = f.Close()
}

// ReadNewEvents reads any newly appended JSON-lines events starting at lineOffset.
func ReadNewEvents(eventsFile string, lineOffset int) ([]EventRecord, int) {
	f, err := os.Open(eventsFile)
	if err != nil {
		return nil, lineOffset
	}
	defer f.Close()
	var events []EventRecord
	scanner := bufio.NewScanner(f)
	scanner.Buffer(make([]byte, 32*1024), 1024*1024)
	idx := 0
	for scanner.Scan() {
		idx++
		if idx <= lineOffset {
			continue
		}
		var rec EventRecord
		if err := json.Unmarshal(scanner.Bytes(), &rec); err == nil {
			events = append(events, rec)
		}
	}
	return events, idx
}

func sanitizeSecretKey(k string) string {
	var b strings.Builder
	for _, r := range strings.ToLower(strings.TrimSpace(k)) {
		if (r >= 'a' && r <= 'z') || (r >= '0' && r <= '9') || r == '_' || r == '-' {
			b.WriteRune(r)
		}
	}
	return b.String()
}

func writePrivateFile(path string, data []byte, mode os.FileMode) error {
	f, err := os.OpenFile(path, os.O_WRONLY|os.O_CREATE|os.O_EXCL, mode)
	if err != nil {
		return err
	}
	if len(data) > 0 {
		if _, err := f.Write(data); err != nil {
			_ = f.Close()
			return err
		}
	}
	if err := f.Sync(); err != nil {
		_ = f.Close()
		return err
	}
	return f.Close()
}
