package backend

import (
	"context"
	"errors"
	"fmt"
	"os"
	"os/user"
	"path/filepath"
	"runtime"
	"strings"
	"sync"
	"time"

	"github.com/ORNL/oscar/oscar-ctl/pkg/bundle"
	"github.com/ORNL/oscar/oscar-ctl/pkg/crypto"
	"github.com/ORNL/oscar/oscar-ctl/pkg/elevation"
	"github.com/ORNL/oscar/oscar-ctl/pkg/i18n"
	"github.com/ORNL/oscar/oscar-ctl/pkg/imager"
	"github.com/ORNL/oscar/oscar-ctl/pkg/update"
	"github.com/ORNL/oscar/oscar-ctl/pkg/version"
	"github.com/wailsapp/wails/v3/pkg/application"
)

// BootstrapInfo is returned to the frontend on initial load.
type BootstrapInfo struct {
	HostOS            string                    `json:"hostOs"`
	HostArch          string                    `json:"hostArch"`
	Version           string                    `json:"version"`
	DetectedLang      string                    `json:"detectedLang"`
	DetectedTimezone  string                    `json:"detectedTimezone"`
	DefaultInstallDir string                    `json:"defaultInstallDir"`
	LocalStatus       imager.LocalInstallStatus `json:"localStatus"`
	Locales           i18n.Bundle               `json:"locales"`
}

// ReleaseCatalog wraps the Ed25519-verified imager-manifest.json (or safe offline fallback)
// so installed Imager apps always track Latest OSCAR and future Ubuntu LTS series.
type ReleaseCatalog struct {
	Manifest          bundle.ImagerManifest `json:"manifest"`
	Online            bool                  `json:"online"`
	UpdateRecommended bool                  `json:"updateRecommended"`
	Warning           string                `json:"warning,omitempty"`
}

// CacheStatus summarizes verified local cached downloads in the user's cache folder.
type CacheStatus struct {
	CacheDir             string `json:"cacheDir"`
	ISOCached            string `json:"isoCached,omitempty"`
	BundleCached         string `json:"bundleCached,omitempty"`
	BundleCachedVersion  string `json:"bundleCachedVersion,omitempty"`
	ArchiveCached        string `json:"archiveCached,omitempty"`
	ArchiveCachedVersion string `json:"archiveCachedVersion,omitempty"`
	ReadyForUSB          bool   `json:"readyForUsb"`
	ReadyForLocal        bool   `json:"readyForLocal"`
	MatchesLatestUSB     bool   `json:"matchesLatestUsb"`
	MatchesLatestLocal   bool   `json:"matchesLatestLocal"`
}

// StartJobRequest carries user selections from the 3-card Wails frontend.
type StartJobRequest struct {
	Mode                string `json:"mode"` // "local" | "server" | "desktop"
	UbuntuSeries        string `json:"ubuntuSeries"`
	OscarVersion        string `json:"oscarVersion"`
	ISOPath             string `json:"isoPath"`
	BundlePath          string `json:"bundlePath"`
	LocalZipPath        string `json:"localZipPath"`
	InstallDir          string `json:"installDir"`
	LocalRuntime        string `json:"localRuntime"` // auto | docker | wsl-native | docker-desktop | lima
	HTTPSPort           int    `json:"httpsPort"`
	BackupMode          string `json:"backupMode"` // disabled | continual | single
	BackupDir           string `json:"backupDir"`
	FederationHubURL    string `json:"federationHubUrl"`
	InstallMacDaemon    bool   `json:"installMacDaemon"`
	DeviceID            string `json:"deviceId"`
	ConfirmToken        string `json:"confirmToken"`
	Hostname            string `json:"hostname"`
	Username            string `json:"username"`
	LinuxPassword       string `json:"linuxPassword"`
	OperatorUser        string `json:"operatorUser"`
	OperatorPassword    string `json:"operatorPassword"`
	OscarWebPassword    string `json:"oscarWebPassword"`
	LUKSPassphrase      string `json:"luksPassphrase"`
	RequireSudoPassword bool   `json:"requireSudoPassword"`
	SSHKeyFile          string `json:"sshKeyFile"`
	SSHKeysOnly         bool   `json:"sshKeysOnly"`
	LanesFile           string `json:"lanesFile"`
	SeedDir             string `json:"seedDir"`
	AutoInitOscar       bool   `json:"autoInitOscar"`
	StaticIP            string `json:"staticIp"`
	Gateway             string `json:"gateway"`
	DNS                 string `json:"dns"`
	NTP                 string `json:"ntp"`
	WiFiSSID            string `json:"wifiSsid"`
	WiFiPassword        string `json:"wifiPassword"`
	WiFiSecurity        string `json:"wifiSecurity"`
	WiFiCountry         string `json:"wifiCountry"`
	WiFiHidden          bool   `json:"wifiHidden"`
	TargetLanguage      string `json:"targetLanguage"`
	KeyboardLayout      string `json:"keyboardLayout"`
	Timezone            string `json:"timezone"`
}

// JobSnapshot captures current job state for polling or Wails event hydration.
type JobSnapshot struct {
	Status     string            `json:"status"` // idle | running | done | failed | cancelled
	PhaseIndex int               `json:"phaseIndex"`
	Phase      string            `json:"phase"`
	Percent    int               `json:"percent"`
	Message    string            `json:"message"`
	Metrics    string            `json:"metrics"`
	Error      string            `json:"error"`
	Logs       []string          `json:"logs"`
	Result     map[string]string `json:"result"`
}

// ImagerService exposes unprivileged GUI operations and mediates single-prompt elevation
// strictly to the signed adjacent `oscar-ctl` helper.
type ImagerService struct {
	mu               sync.Mutex
	app              *application.App
	state            JobSnapshot
	allowedArtifacts map[string]string
	cancel           context.CancelFunc
	pubKeyPath       string
}

// NewImagerService initializes an unprivileged ImagerService instance.
func NewImagerService() *ImagerService {
	return &ImagerService{
		state: JobSnapshot{
			Status: "idle",
			Logs:   []string{},
			Result: map[string]string{},
		},
		allowedArtifacts: map[string]string{},
	}
}

// AttachApp binds the Wails v3 application handle for native dialogs, browser open, and event emission.
func (s *ImagerService) AttachApp(app *application.App) {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.app = app
}

// Bootstrap returns OS metadata, 11-language packs, detected existing local OSCAR install, and defaults.
func (s *ImagerService) Bootstrap() (BootstrapInfo, error) {
	cat, err := i18n.LoadEmbedded()
	if err != nil {
		return BootstrapInfo{}, err
	}
	defDir := imager.DefaultLocalInstallDir()
	return BootstrapInfo{
		HostOS:            runtime.GOOS,
		HostArch:          runtime.GOARCH,
		Version:           version.Version,
		DetectedLang:      cat.DetectSystemLanguage(),
		DetectedTimezone:  detectLocalTimezone(),
		DefaultInstallDir: defDir,
		LocalStatus:       imager.DetectLocalInstallation(defDir),
		Locales:           cat.ExportBundle(),
	}, nil
}

// InspectLocalInstall checks whether an existing OSCAR 4.0.0+ deployment exists in dir.
func (s *ImagerService) InspectLocalInstall(dir string) imager.LocalInstallStatus {
	return imager.DetectLocalInstallation(dir)
}

// ListDrives enumerates safe removable USB drives unprivileged (strictly excluding OS & OSCAR_BACKUP disks).
func (s *ImagerService) ListDrives() ([]imager.DriveInfo, error) {
	ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
	defer cancel()
	drives, err := imager.ListSafeUSBDrives(ctx)
	if err != nil {
		return nil, err
	}
	if drives == nil {
		drives = []imager.DriveInfo{}
	}
	return drives, nil
}

// FetchReleaseCatalog downloads and Ed25519-verifies `imager-manifest.json` from the
// Latest OSCAR GitHub Release, gracefully falling back to built-in defaults if offline.
func (s *ImagerService) FetchReleaseCatalog() ReleaseCatalog {
	ctx, cancel := context.WithTimeout(context.Background(), 12*time.Second)
	defer cancel()

	pubKey, err := s.resolvePubKeyPath()
	if err != nil {
		return ReleaseCatalog{
			Manifest: bundle.DefaultImagerManifest(""),
			Online:   false,
			Warning:  "Offline mode (release public key unavailable): " + err.Error(),
		}
	}
	dl := bundle.NewDownloader()
	man, err := dl.FetchSignedImagerManifest(ctx, "", pubKey, defaultCacheDir())
	if err != nil {
		// Distinguish hard Ed25519 tampering errors from normal offline state
		if strings.Contains(err.Error(), "Ed25519 signature verification FAILED") {
			return ReleaseCatalog{
				Manifest: bundle.DefaultImagerManifest(""),
				Online:   false,
				Warning:  err.Error(),
			}
		}
		return ReleaseCatalog{
			Manifest: bundle.DefaultImagerManifest(""),
			Online:   false,
		}
	}

	updRec := false
	if man.MinImagerVersion != "" && version.Version != "" && version.Version != "dev" {
		if update.CompareSemver(man.MinImagerVersion, version.Version) > 0 {
			updRec = true
		}
	}
	s.mu.Lock()
	if man.ImagerReleaseURL != "" {
		s.allowedArtifacts["imagerUpdate"] = man.ImagerReleaseURL
	}
	s.mu.Unlock()

	return ReleaseCatalog{
		Manifest:          man,
		Online:            true,
		UpdateRecommended: updRec,
	}
}

// InspectCache checks the user's cache folder for previously verified ISO and OSCAR archive files,
// comparing cached versions against latestVersion (if known) so stale caches aren't confused with Latest.
func (s *ImagerService) InspectCache(profile, ubuntuSeries, latestVersion string) CacheStatus {
	if ubuntuSeries == "" {
		ubuntuSeries = "26.04"
	}
	flavor := "live-server"
	if profile == imager.ProfileDesktop {
		flavor = "desktop"
	}
	cdir := defaultCacheDir()
	st := CacheStatus{CacheDir: cdir}
	wantVer := strings.TrimPrefix(strings.TrimSpace(latestVersion), "v")

	if entries, err := os.ReadDir(cdir); err == nil {
		for _, e := range entries {
			if e.IsDir() {
				continue
			}
			name := e.Name()
			full := filepath.Join(cdir, name)
			if _, err := os.Stat(full + ".verified.sha256"); err != nil {
				continue
			}
			if strings.HasPrefix(name, "ubuntu-"+ubuntuSeries) && strings.HasSuffix(name, "-"+flavor+"-amd64.iso") {
				if st.ISOCached == "" || name > filepath.Base(st.ISOCached) {
					st.ISOCached = full
				}
			}
			if strings.HasPrefix(name, "oscar-") && strings.HasSuffix(name, "-ubuntu-x86_64-offline-full.zip") {
				ver := strings.TrimSuffix(strings.TrimPrefix(name, "oscar-"), "-ubuntu-x86_64-offline-full.zip")
				if st.BundleCached == "" || update.CompareSemver(ver, st.BundleCachedVersion) > 0 {
					st.BundleCached = full
					st.BundleCachedVersion = ver
				}
			}
			if strings.HasPrefix(name, "oscar-") && strings.HasSuffix(name, ".zip") && !strings.Contains(name, "offline") && !strings.Contains(name, "source") {
				ver := strings.TrimSuffix(strings.TrimPrefix(name, "oscar-"), ".zip")
				if st.ArchiveCached == "" || update.CompareSemver(ver, st.ArchiveCachedVersion) > 0 {
					st.ArchiveCached = full
					st.ArchiveCachedVersion = ver
				}
			}
		}
	}
	st.MatchesLatestUSB = st.BundleCached != "" && (wantVer == "" || st.BundleCachedVersion == wantVer)
	st.MatchesLatestLocal = st.ArchiveCached != "" && (wantVer == "" || st.ArchiveCachedVersion == wantVer)
	st.ReadyForUSB = st.ISOCached != "" && st.MatchesLatestUSB
	st.ReadyForLocal = st.MatchesLatestLocal
	return st
}

// GeneratePassword produces a strong cryptographic password for the customization modal.
func (s *ImagerService) GeneratePassword(groups, groupLen int) (string, error) {
	if groups <= 0 {
		groups = 4
	}
	if groupLen <= 0 {
		groupLen = 4
	}
	return crypto.GenerateRandomPassphrase(groups, groupLen)
}

// BrowseFile opens a native OS file or folder picker via Wails v3 Dialog API.
func (s *ImagerService) BrowseFile(kind string) (string, error) {
	s.mu.Lock()
	app := s.app
	s.mu.Unlock()
	if app == nil {
		return "", errors.New("native dialog unavailable in headless mode")
	}

	dlg := app.Dialog.OpenFile()
	switch kind {
	case "dir":
		dlg.SetTitle("Select Folder").CanChooseDirectories(true).CanChooseFiles(false)
	case "iso":
		dlg.SetTitle("Select Ubuntu LTS ISO").AddFilter("Ubuntu ISO (*.iso)", "*.iso")
	case "zip":
		dlg.SetTitle("Select OSCAR Release Archive").AddFilter("OSCAR Archive (*.zip)", "*.zip")
	case "lanes":
		dlg.SetTitle("Select Lanes / Config File").AddFilter("Lanes or Config (*.csv, *.json)", "*.csv;*.json")
	case "pubkey":
		dlg.SetTitle("Select SSH Public Key").AddFilter("SSH Public Key (*.pub)", "*.pub")
	default:
		return "", fmt.Errorf("unsupported browse kind %q", kind)
	}
	path, err := dlg.PromptForSingleSelection()
	if err != nil {
		return "", nil
	}
	return path, nil
}

// GetJobSnapshot returns the current job status snapshot.
func (s *ImagerService) GetJobSnapshot() JobSnapshot {
	s.mu.Lock()
	defer s.mu.Unlock()
	cp := s.state
	cp.Logs = append([]string(nil), s.state.Logs...)
	cp.Result = make(map[string]string, len(s.state.Result))
	for k, v := range s.state.Result {
		cp.Result[k] = v
	}
	return cp
}

// CancelJob cancels an in-progress download or elevated job.
func (s *ImagerService) CancelJob() error {
	s.mu.Lock()
	cancel := s.cancel
	s.mu.Unlock()
	if cancel != nil {
		cancel()
	}
	return nil
}

// OpenArtifact opens an allowlisted output artifact (OSCAR Console URL, local 0600 PDF, or HTML guide).
func (s *ImagerService) OpenArtifact(kind string) error {
	s.mu.Lock()
	target := s.allowedArtifacts[kind]
	app := s.app
	s.mu.Unlock()
	if target == "" {
		return fmt.Errorf("artifact %q is not available", kind)
	}
	if app == nil {
		return errors.New("native browser/file opener unavailable in headless mode")
	}
	if kind == "oscarUrl" || kind == "imagerUpdate" {
		return app.Browser.OpenURL(target)
	}
	return app.Browser.OpenFile(target)
}

// StartJob validates the request, downloads/verifies artifacts UNPRIVILEGED, then elevates ONLY the
// signed adjacent `oscar-ctl` helper via a single native OS prompt, and emits local 0600 handover files.
func (s *ImagerService) StartJob(req StartJobRequest) error {
	s.mu.Lock()
	if s.state.Status == "running" {
		s.mu.Unlock()
		return errors.New("an installation or imaging job is already running")
	}
	ctx, cancel := context.WithCancel(context.Background())
	s.cancel = cancel
	s.allowedArtifacts = map[string]string{}
	s.state = JobSnapshot{
		Status:     "running",
		PhaseIndex: 0,
		Phase:      "verify",
		Percent:    2,
		Message:    "Preparing...",
		Logs:       []string{},
		Result:     map[string]string{},
	}
	s.mu.Unlock()
	s.emitProgress()

	go s.runWorker(ctx, req)
	return nil
}

func (s *ImagerService) runWorker(ctx context.Context, req StartJobRequest) {
	defer func() {
		s.mu.Lock()
		s.cancel = nil
		s.mu.Unlock()
	}()

	cacheDir := defaultCacheDir()
	dl := bundle.NewDownloader()
	pubKeyPath, err := s.resolvePubKeyPath()
	if err != nil {
		s.failJob(err)
		return
	}

	dlProgress := func(p bundle.DownloadProgress) {
		pct := 15
		if p.TotalBytes > 0 {
			pct = min(45, max(5, int((p.DoneBytes*45)/p.TotalBytes)))
		}
		metrics := fmt.Sprintf("%s / %s", imager.FormatBytesHuman(uint64(max(0, p.DoneBytes))), imager.FormatBytesHuman(uint64(max(0, p.TotalBytes))))
		if p.SpeedBps > 1024 {
			metrics += fmt.Sprintf(" · %.1f MB/s", p.SpeedBps/(1024*1024))
		}
		s.updateState(func(st *JobSnapshot) {
			st.PhaseIndex = 0
			st.Phase = "download"
			st.Percent = pct
			st.Metrics = metrics
		})
	}

	if req.Mode == "local" {
		// On macOS, limactl must run unprivileged as the normal GUI user (limactl refuses euid == 0).
		// Only resolve the elevated helper upfront on Linux/Windows or when macOS LaunchDaemon install is requested.
		helperPath := ""
		if runtime.GOOS != "darwin" || req.InstallMacDaemon {
			var err error
			helperPath, err = elevation.ResolveAdjacentHelper()
			if err != nil {
				s.failJob(err)
				return
			}
		}
		s.runLocalHostJob(ctx, req, dl, cacheDir, pubKeyPath, helperPath, dlProgress)
		return
	}

	helperPath, err := elevation.ResolveAdjacentHelper()
	if err != nil {
		s.failJob(err)
		return
	}
	s.runUSBImagerJob(ctx, req, dl, cacheDir, pubKeyPath, helperPath, dlProgress)
}

func (s *ImagerService) runLocalHostJob(ctx context.Context, req StartJobRequest, dl *bundle.Downloader, cacheDir, pubKeyPath, helperPath string, dlProgress bundle.ProgressFunc) {
	s.appendLog("Starting Local Host Install / Upgrade mode (unprivileged download & Ed25519 verification)...")
	archivePath := strings.TrimSpace(req.LocalZipPath)
	archiveSHA := ""
	archiveSig := ""

	if archivePath == "" {
		s.setStatus(0, "download", 5, "Downloading & verifying signed OSCAR release archive (Ed25519 + SHA-256)...")
		verified, err := dl.DownloadAndVerifyOscarAsset(ctx, "standard", req.OscarVersion, cacheDir, "", pubKeyPath, dlProgress)
		if err != nil {
			s.failJob(err)
			return
		}
		archivePath = verified.Path
		archiveSHA = verified.SHA256
		archiveSig = verified.SigPath
		s.appendLog("Verified OSCAR archive (Ed25519 + SHA-256): " + verified.Filename)
	} else {
		sum, err := crypto.SHA256File(archivePath)
		if err != nil {
			s.failJob(err)
			return
		}
		archiveSHA = sum
		if _, err := os.Stat(archivePath + ".sig"); err == nil {
			ok, verr := crypto.VerifyEd25519File(archivePath, archivePath+".sig", pubKeyPath)
			if verr != nil || !ok {
				s.failJob(errors.New("Ed25519 signature verification failed for local OSCAR archive"))
				return
			}
			archiveSig = archivePath + ".sig"
			s.appendLog("Verified local OSCAR archive Ed25519 signature.")
		}
	}

	installDir := strings.TrimSpace(req.InstallDir)
	if installDir == "" {
		installDir = imager.DefaultLocalInstallDir()
	}
	hostname := strings.TrimSpace(req.Hostname)
	if hostname == "" {
		hostname = "localhost"
	}
	port := req.HTTPSPort
	if port <= 0 {
		port = 443
	}

	// Pre-hash OSCAR admin password unprivileged so plaintext does not even need to cross elevation!
	existing := imager.DetectLocalInstallation(installDir)
	isUpgrade := existing.Installed && existing.UpgradeEligible
	oscarWebPW := req.OscarWebPassword
	oscarPWHash := ""
	if !isUpgrade {
		if oscarWebPW == "" {
			gen, err := crypto.GenerateRandomPassphrase(4, 4)
			if err != nil {
				s.failJob(err)
				return
			}
			oscarWebPW = gen
		} else if err := crypto.ValidatePassword(oscarWebPW, "OSCAR web admin password", 14); err != nil {
			s.failJob(err)
			return
		}
		h, err := crypto.EncodeOscarAdminPBKDF2(oscarWebPW)
		if err != nil {
			s.failJob(err)
			return
		}
		oscarPWHash = h
	}

	localSpec := imager.LocalInstallSpec{
		ArchivePath:      archivePath,
		InstallDir:       installDir,
		Hostname:         hostname,
		HTTPSPort:        port,
		Runtime:          req.LocalRuntime,
		BackupMode:       req.BackupMode,
		BackupDir:        req.BackupDir,
		FederationHubURL: req.FederationHubURL,
		Language:         req.TargetLanguage,
		Timezone:         req.Timezone,
		OscarAdminPWHash: oscarPWHash,
		IsUpgrade:        isUpgrade,
		InstallDaemon:    req.InstallMacDaemon,
	}

	oscarURL := fmt.Sprintf("https://%s/", hostname)
	if port != 443 {
		oscarURL = fmt.Sprintf("https://%s:%d/", hostname, port)
	}

	if runtime.GOOS == "darwin" {
		// macOS Lima/vz VM management MUST run unprivileged as the normal GUI user because
		// limactl refuses euid == 0. Run ExecuteLocalInstall directly in-process with InstallDaemon=false,
		// then perform a single elevated helper invocation ONLY if LaunchDaemon installation was requested.
		localSpec.InstallDaemon = false
		maxPct := 98
		if req.InstallMacDaemon {
			maxPct = 92
		}
		localSink := func(ev imager.ProgressEvent) {
			s.updateState(func(st *JobSnapshot) {
				if ev.PhaseIndex > st.PhaseIndex && ev.PhaseIndex < 3 {
					st.PhaseIndex = ev.PhaseIndex
				}
				if ev.Phase != "" && ev.Phase != "done" {
					st.Phase = ev.Phase
				}
				if ev.Percent > st.Percent {
					st.Percent = min(ev.Percent, maxPct)
				}
				if ev.Message != "" {
					st.Message = ev.Message
				}
				if ev.Metrics != "" {
					st.Metrics = ev.Metrics
				}
				if ev.LogLine != "" {
					st.Logs = appendBoundedLog(st.Logs, imager.RedactLogLine(ev.LogLine))
				}
			})
		}

		localRes, err := imager.ExecuteLocalInstall(ctx, localSpec, localSink)
		if err != nil {
			s.failJob(err)
			return
		}
		if localRes != nil && localRes.OscarURL != "" {
			oscarURL = localRes.OscarURL
		}

		if req.InstallMacDaemon {
			ownerUser := ""
			if u, uerr := user.Current(); uerr == nil && strings.TrimSpace(u.Username) != "" {
				ownerUser = strings.TrimSpace(u.Username)
			}
			if ownerUser == "" {
				ownerUser = strings.TrimSpace(os.Getenv("USER"))
			}
			daemonJob, err := elevation.PrepareJob(elevation.JobSpec{
				Kind: elevation.JobKindMacOSDaemon,
				MacOSDaemon: &imager.MacOSDaemonSpec{
					ReleaseDir:  localRes.ReleaseDir,
					OwnerUser:   ownerUser,
					HardenPower: true,
				},
			}, nil)
			if err != nil {
				s.failJob(err)
				return
			}
			defer daemonJob.Scrub()

			s.setStatus(2, "elevate-daemon", 93, "Requesting administrator permission to install macOS LaunchDaemons...")
			if _, err := elevation.RunElevated(ctx, helperPath, daemonJob, s.handleElevatedEvent); err != nil {
				s.failJob(err)
				return
			}
		}
	} else {
		jobSpec := elevation.JobSpec{
			Kind:                   elevation.JobKindLocalInstall,
			ExpectedArchiveSHA256:  archiveSHA,
			ExpectedArchiveSigPath: archiveSig,
			PubKeyPEMPath:          pubKeyPath,
			LocalInstall:           &localSpec,
		}

		job, err := elevation.PrepareJob(jobSpec, nil)
		if err != nil {
			s.failJob(err)
			return
		}
		defer job.Scrub()

		s.setStatus(1, "elevate", 48, "Requesting single administrator elevation for oscar-ctl...")
		finalRec, err := elevation.RunElevated(ctx, helperPath, job, s.handleElevatedEvent)
		if err != nil {
			s.failJob(err)
			return
		}
		if finalRec != nil && finalRec.LocalRes != nil && finalRec.LocalRes.OscarURL != "" {
			oscarURL = finalRec.LocalRes.OscarURL
		}
	}

	// Emit local 0600 2-page Technician Handover One-Sheet PDF under normal user ownership!
	pdfPath := defaultHandoverPath(hostname, ".pdf")
	_ = imager.WriteTechnicianOneSheetPDF(pdfPath, imager.OneSheetData{
		Hostname:              hostname,
		Username:              "local-host",
		InstallProfile:        "local",
		OscarWebPasswordPlain: oscarWebPW,
		BundlePath:            archivePath,
		BundleSHA256:          archiveSHA,
		TargetDesc:            fmt.Sprintf("Local Host (%s/%s) -> %s", runtime.GOOS, runtime.GOARCH, installDir),
		GeneratedUTC:          time.Now().UTC().Format(time.RFC3339),
	})

	resMap := map[string]string{"oscarUrl": oscarURL}
	if _, err := os.Stat(pdfPath); err == nil {
		resMap["handoverPdf"] = pdfPath
	}
	s.finishJob(resMap)
}

func (s *ImagerService) runUSBImagerJob(ctx context.Context, req StartJobRequest, dl *bundle.Downloader, cacheDir, pubKeyPath, helperPath string, dlProgress bundle.ProgressFunc) {
	if req.ConfirmToken != imager.ConfirmEraseUSB {
		s.failJob(errors.New("destructive confirmation token ERASE-USB is required"))
		return
	}
	profile := req.Mode
	if profile != imager.ProfileDesktop {
		profile = imager.ProfileServer
	}
	series := strings.TrimSpace(req.UbuntuSeries)
	if series == "" {
		series = "26.04"
	}

	isoPath := strings.TrimSpace(req.ISOPath)
	isoSHA := ""
	if isoPath == "" {
		s.setStatus(0, "download", 5, "Resolving & downloading official Ubuntu LTS ISO (SHA-256 verified)...")
		uInfo, err := dl.DiscoverUbuntuISO(ctx, series, profile, "")
		if err != nil {
			s.failJob(err)
			return
		}
		s.appendLog(fmt.Sprintf("Resolved official Ubuntu ISO: %s (SHA-256 %s...)", uInfo.Filename, uInfo.SHA256[:16]))
		dest := filepath.Join(cacheDir, uInfo.Filename)
		if err := dl.DownloadFileResumable(ctx, uInfo.URL, dest, uInfo.SHA256, dlProgress); err != nil {
			s.failJob(err)
			return
		}
		isoPath = dest
		isoSHA = uInfo.SHA256
	} else {
		sum, err := crypto.SHA256File(isoPath)
		if err != nil {
			s.failJob(err)
			return
		}
		isoSHA = sum
	}

	bundlePath := strings.TrimSpace(req.BundlePath)
	bundleSHA := ""
	bundleSig := ""
	if bundlePath == "" {
		s.setStatus(0, "download", 25, "Downloading & verifying signed OSCAR offline bundle (Ed25519 + SHA-256)...")
		oInfo, err := dl.DownloadAndVerifyOscarAsset(ctx, "offline-full", req.OscarVersion, cacheDir, "", pubKeyPath, dlProgress)
		if err != nil {
			s.failJob(err)
			return
		}
		bundlePath = oInfo.Path
		bundleSHA = oInfo.SHA256
		bundleSig = oInfo.SigPath
		s.appendLog("Verified OSCAR offline bundle (Ed25519 + SHA-256): " + oInfo.Filename)
	} else {
		sum, err := crypto.SHA256File(bundlePath)
		if err != nil {
			s.failJob(err)
			return
		}
		bundleSHA = sum
		if _, err := os.Stat(bundlePath + ".sig"); err == nil {
			ok, verr := crypto.VerifyEd25519File(bundlePath, bundlePath+".sig", pubKeyPath)
			if verr != nil || !ok {
				s.failJob(errors.New("Ed25519 signature verification failed for local OSCAR offline bundle"))
				return
			}
			bundleSig = bundlePath + ".sig"
		}
	}

	// Pre-generate/hash passwords in unprivileged process so local 0600 Handover PDF stays owned by normal user!
	linuxPW := req.LinuxPassword
	if linuxPW == "" {
		gen, err := crypto.GenerateRandomPassphrase(4, 4)
		if err != nil {
			s.failJob(err)
			return
		}
		linuxPW = gen
	} else if err := crypto.ValidatePassword(linuxPW, "Linux admin password", 12); err != nil {
		s.failJob(err)
		return
	}
	linuxHash, err := crypto.HashLinuxSHA512Crypt(linuxPW)
	if err != nil {
		s.failJob(err)
		return
	}

	opPW := req.OperatorPassword
	opHash := ""
	if profile == imager.ProfileDesktop {
		if opPW == "" {
			gen, err := crypto.GenerateRandomPassphrase(1, 20)
			if err != nil {
				s.failJob(err)
				return
			}
			opPW = gen
		} else if err := crypto.ValidatePassword(opPW, "Local operator desktop password", 10); err != nil {
			s.failJob(err)
			return
		}
		h, err := crypto.HashLinuxSHA512Crypt(opPW)
		if err != nil {
			s.failJob(err)
			return
		}
		opHash = h
	}

	oscarPW, oscarHash, err := resolveUSBWebAdminPassword(req.AutoInitOscar, req.OscarWebPassword)
	if err != nil {
		s.failJob(err)
		return
	}

	var sshKeys []string
	if req.SSHKeyFile != "" {
		if raw, rerr := os.ReadFile(req.SSHKeyFile); rerr == nil {
			for _, ln := range strings.Split(string(raw), "\n") {
				ln = strings.TrimSpace(strings.TrimSuffix(ln, "\r"))
				if ln != "" && !strings.HasPrefix(ln, "#") {
					sshKeys = append(sshKeys, ln)
				}
			}
		}
	}

	hostname := strings.TrimSpace(req.Hostname)
	if hostname == "" {
		hostname = "oscar-host"
	}

	secrets := map[string]string{}
	if req.LUKSPassphrase != "" {
		secrets["luks_pw"] = req.LUKSPassphrase
	}
	if req.WiFiPassword != "" {
		secrets["wifi_pw"] = req.WiFiPassword
	}

	jobSpec := elevation.JobSpec{
		Kind:                  elevation.JobKindUSBImage,
		ExpectedISOSHA256:     isoSHA,
		ExpectedBundleSHA256:  bundleSHA,
		ExpectedBundleSigPath: bundleSig,
		PubKeyPEMPath:         pubKeyPath,
		USB: &imager.USBSpec{
			Profile:                profile,
			ISOPath:                isoPath,
			OfflineBundlePath:      bundlePath,
			DeviceID:               req.DeviceID,
			ConfirmToken:           imager.ConfirmEraseUSB,
			Hostname:               hostname,
			Username:               fallbackStr(req.Username, "oscaradmin"),
			PasswordHash:           linuxHash,
			OperatorUser:           fallbackStr(req.OperatorUser, "oscarop"),
			OperatorPasswordHash:   opHash,
			RequireSudoPassword:    req.RequireSudoPassword,
			SSHKeys:                sshKeys,
			SSHKeysOnly:            req.SSHKeysOnly,
			OscarAdminPasswordHash: oscarHash,
			AutoInitOscar:          req.AutoInitOscar,
			LanesFile:              req.LanesFile,
			SeedDir:                req.SeedDir,
			StaticIP:               req.StaticIP,
			Gateway:                req.Gateway,
			DNS:                    req.DNS,
			NTP:                    req.NTP,
			WiFiSSID:               req.WiFiSSID,
			WiFiSecurity:           fallbackStr(req.WiFiSecurity, "wpa2-psk"),
			WiFiCountry:            fallbackStr(req.WiFiCountry, "US"),
			WiFiHidden:             req.WiFiHidden,
			TargetLanguage:         fallbackStr(req.TargetLanguage, "en"),
			KeyboardLayout:         fallbackStr(req.KeyboardLayout, "us"),
			Timezone:               fallbackStr(req.Timezone, "UTC"),
			NoOneSheetPDF:          true, // Generated below as normal user!
			EjectAfterWrite:        true,
		},
	}

	job, err := elevation.PrepareJob(jobSpec, secrets)
	if err != nil {
		s.failJob(err)
		return
	}
	defer job.Scrub()

	s.setStatus(1, "elevate", 48, "Requesting single administrator elevation for oscar-ctl...")
	finalRec, err := elevation.RunElevated(ctx, helperPath, job, s.handleElevatedEvent)
	if err != nil {
		s.failJob(err)
		return
	}

	verifiedBundleSHA := bundleSHA
	targetDesc := req.DeviceID
	var manuals []string
	if finalRec != nil && finalRec.USBResult != nil {
		if finalRec.USBResult.VerifiedBundleSHA != "" {
			verifiedBundleSHA = finalRec.USBResult.VerifiedBundleSHA
		}
		if finalRec.USBResult.Target != "" {
			targetDesc = finalRec.USBResult.Target
		}
		manuals = finalRec.USBResult.BundledManuals
	}

	// Generate local-only 0600 2-page Technician Handover One-Sheet PDF & 11-lang confidential HTML Guide
	// strictly as the unprivileged user (NEVER written to the USB drive!).
	genUTC := time.Now().UTC().Format(time.RFC3339)
	pdfOut := defaultHandoverPath(hostname, ".pdf")
	htmlOut := defaultHandoverPath(hostname, ".html")

	if err := imager.WriteTechnicianOneSheetPDF(pdfOut, imager.OneSheetData{
		Hostname:              hostname,
		Username:              fallbackStr(req.Username, "oscaradmin"),
		InstallProfile:        profile,
		OperatorUser:          fallbackStr(req.OperatorUser, "oscarop"),
		OperatorPasswordPlain: opPW,
		LinuxPasswordPlain:    linuxPW,
		RequireSudoPassword:   req.RequireSudoPassword,
		LUKSPassphrase:        req.LUKSPassphrase,
		SSHKeysOnly:           req.SSHKeysOnly,
		SSHKeys:               sshKeys,
		OscarWebPasswordPlain: oscarPW,
		AutoInitOscar:         req.AutoInitOscar,
		ISOPath:               isoPath,
		BundlePath:            bundlePath,
		BundleSHA256:          verifiedBundleSHA,
		LanesFile:             req.LanesFile,
		SeedDir:               req.SeedDir,
		StaticNetworkSummary:  req.StaticIP,
		TargetDesc:            targetDesc,
		GeneratedUTC:          genUTC,
		BundledManuals:        manuals,
	}); err != nil {
		s.appendLog("WARNING: Could not write local One-Sheet PDF: " + err.Error())
	}

	if err := imager.WriteHandoverHTML(htmlOut, imager.HandoverHTMLPayload{
		TargetLanguage:        fallbackStr(req.TargetLanguage, "en"),
		Hostname:              hostname,
		InstallProfile:        profile,
		Username:              fallbackStr(req.Username, "oscaradmin"),
		OperatorUser:          fallbackStr(req.OperatorUser, "oscarop"),
		KeyboardLayout:        fallbackStr(req.KeyboardLayout, "us"),
		Timezone:              fallbackStr(req.Timezone, "UTC"),
		AutoInitOscar:         req.AutoInitOscar,
		BundleName:            filepath.Base(bundlePath),
		BundleSHA256:          verifiedBundleSHA,
		ISOName:               filepath.Base(isoPath),
		LanesFile:             filepath.Base(req.LanesFile),
		StaticNetwork:         req.StaticIP,
		GeneratedUTC:          genUTC,
		LinuxPasswordPlain:    linuxPW,
		OscarWebPasswordPlain: oscarPW,
		OperatorPasswordPlain: opPW,
		LUKSPassphrase:        req.LUKSPassphrase,
	}, true); err != nil {
		s.appendLog("WARNING: Could not write local Handover Guide HTML: " + err.Error())
	}

	resMap := map[string]string{}
	if _, err := os.Stat(pdfOut); err == nil {
		resMap["handoverPdf"] = pdfOut
	}
	if _, err := os.Stat(htmlOut); err == nil {
		resMap["handoverHtml"] = htmlOut
	}
	s.finishJob(resMap)
}

func (s *ImagerService) handleElevatedEvent(ev elevation.EventRecord) {
	s.updateState(func(st *JobSnapshot) {
		if ev.PhaseIndex > st.PhaseIndex {
			st.PhaseIndex = ev.PhaseIndex
		}
		if ev.Phase != "" {
			st.Phase = ev.Phase
		}
		if ev.Percent > st.Percent && ev.Percent <= 98 {
			st.Percent = ev.Percent
		}
		if ev.Message != "" {
			st.Message = ev.Message
		}
		if ev.Metrics != "" {
			st.Metrics = ev.Metrics
		}
		if ev.LogLine != "" {
			st.Logs = appendBoundedLog(st.Logs, ev.LogLine)
		}
	})
}

func (s *ImagerService) setStatus(phaseIdx int, phase string, pct int, msg string) {
	s.updateState(func(st *JobSnapshot) {
		st.PhaseIndex = phaseIdx
		st.Phase = phase
		st.Percent = pct
		st.Message = msg
		st.Metrics = ""
	})
}

func (s *ImagerService) appendLog(line string) {
	safe := imager.RedactLogLine(line)
	s.updateState(func(st *JobSnapshot) {
		st.Logs = appendBoundedLog(st.Logs, safe)
	})
}

func (s *ImagerService) failJob(err error) {
	msg := imager.RedactLogLine(err.Error())
	s.updateState(func(st *JobSnapshot) {
		st.Status = "failed"
		st.Error = msg
		st.Logs = appendBoundedLog(st.Logs, "ERROR: "+msg)
	})
}

func (s *ImagerService) finishJob(result map[string]string) {
	s.mu.Lock()
	s.allowedArtifacts = make(map[string]string, len(result))
	for k, v := range result {
		s.allowedArtifacts[k] = v
	}
	s.state.Status = "done"
	s.state.PhaseIndex = 3
	s.state.Phase = "done"
	s.state.Percent = 100
	s.state.Metrics = ""
	s.state.Result = result
	s.mu.Unlock()
	s.emitProgress()
}

func (s *ImagerService) updateState(fn func(*JobSnapshot)) {
	s.mu.Lock()
	fn(&s.state)
	s.mu.Unlock()
	s.emitProgress()
}

func (s *ImagerService) emitProgress() {
	snap := s.GetJobSnapshot()
	s.mu.Lock()
	app := s.app
	s.mu.Unlock()
	if app != nil {
		app.Event.Emit("imager:progress", snap)
	}
}

func (s *ImagerService) resolvePubKeyPath() (string, error) {
	if s.pubKeyPath != "" {
		return s.pubKeyPath, nil
	}
	if env := strings.TrimSpace(os.Getenv("OSCAR_RELEASE_SIGNING_PUBKEY")); env != "" {
		return env, nil
	}
	if exe, err := os.Executable(); err == nil {
		exeDir := filepath.Dir(exe)
		for _, cand := range []string{
			filepath.Join(exeDir, "release-signing-pubkey.pem"),
			filepath.Join(exeDir, "..", "Resources", "release-signing-pubkey.pem"),
			"/usr/share/oscar-imager/release-signing-pubkey.pem",
			"/etc/oscar/release-signing-pubkey.pem",
		} {
			if fi, err := os.Lstat(cand); err == nil && fi.Mode().IsRegular() {
				return cand, nil
			}
		}
	}
	// Fallback: materialize the pinned ORNL Ed25519 release public key into cacheDir (0644)
	cdir := defaultCacheDir()
	_ = os.MkdirAll(cdir, 0o755)
	pinnedPath := filepath.Join(cdir, "release-signing-pubkey.pem")
	const pinnedORNLKey = "-----BEGIN PUBLIC KEY-----\nMCowBQYDK2VwAyEArBRRr2bBcgYo1iAmDxKFp5aKisBqBGYeQGgzU0nbbF8=\n-----END PUBLIC KEY-----\n"
	if err := os.WriteFile(pinnedPath, []byte(pinnedORNLKey), 0o644); err != nil {
		return "", err
	}
	return pinnedPath, nil
}

func defaultCacheDir() string {
	if env := strings.TrimSpace(os.Getenv("OSCAR_INSTALLER_CACHE_DIR")); env != "" {
		return env
	}
	if dir, err := os.UserCacheDir(); err == nil && dir != "" {
		return filepath.Join(dir, "oscar-installer")
	}
	return filepath.Join(os.TempDir(), "oscar-installer-cache")
}

func defaultHandoverPath(hostname, ext string) string {
	home, _ := os.UserHomeDir()
	base := home
	if home != "" {
		desk := filepath.Join(home, "Desktop")
		if fi, err := os.Stat(desk); err == nil && fi.IsDir() {
			base = desk
		}
	}
	if base == "" {
		base = "."
	}
	ts := time.Now().Format("20060102-150405")
	slug := strings.Map(func(r rune) rune {
		if (r >= 'a' && r <= 'z') || (r >= 'A' && r <= 'Z') || (r >= '0' && r <= '9') || r == '-' || r == '.' {
			return r
		}
		return '_'
	}, hostname)
	prefix := "OSCAR-Install-OneSheet-"
	if ext == ".html" {
		prefix = "OSCAR-Handover-Guide-"
	}
	return filepath.Join(base, prefix+slug+"-"+ts+ext)
}

func detectLocalTimezone() string {
	if tz := strings.TrimSpace(os.Getenv("TZ")); tz != "" && strings.Contains(tz, "/") {
		return tz
	}
	if b, err := os.ReadFile("/etc/timezone"); err == nil {
		if tz := strings.TrimSpace(string(b)); tz != "" {
			return tz
		}
	}
	if target, err := filepath.EvalSymlinks("/etc/localtime"); err == nil {
		if _, after, ok := strings.Cut(target, "zoneinfo/"); ok && after != "" {
			return after
		}
	}
	return "UTC"
}

func appendBoundedLog(logs []string, line string) []string {
	logs = append(logs, line)
	if len(logs) > 400 {
		logs = logs[len(logs)-400:]
	}
	return logs
}

func fallbackStr(v, def string) string {
	if strings.TrimSpace(v) != "" {
		return strings.TrimSpace(v)
	}
	return def
}

// resolveUSBWebAdminPassword validates or auto-generates an OSCAR web admin password for
// GUI USB builds. When Zero-Touch First Boot (autoInit) is enabled and the user left the
// optional web password blank, it auto-generates a strong 4x4 passphrase (19 chars) so the
// local 0600 Technician Handover PDF/HTML records it and only the PBKDF2 hash goes to USB.
func resolveUSBWebAdminPassword(autoInit bool, provided string) (plain string, hash string, err error) {
	plain = provided
	if plain == "" {
		if !autoInit {
			return "", "", nil
		}
		gen, gerr := crypto.GenerateRandomPassphrase(4, 4)
		if gerr != nil {
			return "", "", gerr
		}
		plain = gen
	} else if verr := crypto.ValidatePassword(plain, "OSCAR web admin password", 14); verr != nil {
		return "", "", verr
	}
	h, herr := crypto.EncodeOscarAdminPBKDF2(plain)
	if herr != nil {
		return "", "", herr
	}
	return plain, h, nil
}
