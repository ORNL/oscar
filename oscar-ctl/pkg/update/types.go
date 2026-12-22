package update

import (
	"fmt"
	"regexp"
)

const (
	DefaultGitHubBaseURL          = "https://github.com/ORNL/oscar"
	UpdaterUserAgent              = "OSCAR-SystemUpdater/4.0"
	ContainerUID                  = 10001
	ContainerGID                  = 10001
	DefaultWaitForBackupSec       = 1800
	MaxWaitForBackupSec           = 3600
	MaxUpdateZipBytes       int64 = 2*1024*1024*1024 + 1024*1024 // 2 GiB + 1 MiB
	MaxExtractZipBytes      int64 = 8 * 1024 * 1024 * 1024       // 8 GiB
	MaxExtractEntries             = 100000
	DefaultMinDiskGiB             = 4.0
	MaxLogTailLines               = 25
	MaxLogLineChars               = 240
	StaleUpdateLockSeconds        = 7200
)

// Canonical updater states matching SystemUpdateHostBridge.java & SystemUpdateApi.ts.
const (
	StateIdle             = "IDLE"
	StateWaitingForBackup = "WAITING_FOR_BACKUP"
	StateRunning          = "RUNNING"
	StateCompleted        = "COMPLETED"
	StateRolledBack       = "ROLLED_BACK"
	StateCancelled        = "CANCELLED"
	StateFailed           = "FAILED"
)

// Canonical updater stages.
const (
	StageIdle                = "IDLE"
	StageWaitingForBackup    = "WAITING_FOR_BACKUP"
	StageChecking            = "CHECKING"
	StageBackingUp           = "BACKING_UP"
	StageDownloading         = "DOWNLOADING"
	StageVerifyingSHA256     = "VERIFYING_SHA256"
	StageExtracting          = "EXTRACTING"
	StageUpgradingContainers = "UPGRADING_CONTAINERS"
	StageWaitingHealthy      = "WAITING_HEALTHY"
	StageRollingBack         = "ROLLING_BACK"
	StageCompleted           = "COMPLETED"
	StageRolledBack          = "ROLLED_BACK"
	StageCancelled           = "CANCELLED"
	StageFailed              = "FAILED"
)

var (
	hex64Re        = regexp.MustCompile(`^[0-9a-fA-F]{64}$`)
	hex64TokenRe   = regexp.MustCompile(`\b([0-9a-fA-F]{64})\b`)
	stagedBundleRe = regexp.MustCompile(`^oscar-[0-9A-Za-z._-]+\.zip$`)
)

// ExitCodeError carries an explicit process exit code (e.g. 130 for Windows CLI cancel-wait).
type ExitCodeError struct {
	Code int
	Err  error
}

func (e *ExitCodeError) Error() string {
	if e.Err != nil {
		return e.Err.Error()
	}
	return fmt.Sprintf("exited with code %d", e.Code)
}

func (e *ExitCodeError) Unwrap() error { return e.Err }

// BridgeRequestError wraps a request-level failure consumed by PollBridge after
// status.json has already been updated to FAILED or ROLLED_BACK. The CLI
// `poll-bridge` worker logs it and exits 0 so systemd/Scheduled-Task agents
// stay healthy while direct Go library callers still observe the error.
type BridgeRequestError struct {
	Err error
}

func (e *BridgeRequestError) Error() string {
	if e.Err != nil {
		return e.Err.Error()
	}
	return "bridge update request failed"
}

func (e *BridgeRequestError) Unwrap() error { return e.Err }

// ActiveJob mirrors the nested activeJob object inside <ctrlDir>/status.json.
type ActiveJob struct {
	RequestID       string `json:"requestId"`
	Action          string `json:"action"`
	State           string `json:"state"`
	Stage           string `json:"stage"`
	ProgressPercent int    `json:"progressPercent"`
	TargetVersion   string `json:"targetVersion"`
	Message         string `json:"message"`
	UpdatedAt       string `json:"updatedAt"`
}

// StatusDocument matches <ctrlDir>/status.json read by SystemUpdateHostBridge.java
// and SystemUpdateApi.ts.
type StatusDocument struct {
	AgentActive        bool       `json:"agentActive"`
	GUIUpdateEnabled   bool       `json:"guiUpdateEnabled"`
	BackupPossible     bool       `json:"backupPossible"`
	State              string     `json:"state"`
	Stage              string     `json:"stage"`
	ProgressPercent    int        `json:"progressPercent"`
	CurrentVersion     string     `json:"currentVersion"`
	ReleaseDir         string     `json:"releaseDir"`
	AvailableDiskGiB   float64    `json:"availableDiskGib"`
	UpdatedAt          string     `json:"updatedAt"`
	Cancellable        bool       `json:"cancellable"`
	WaitElapsedSeconds int        `json:"waitElapsedSeconds"`
	WaitBudgetSeconds  int        `json:"waitBudgetSeconds"`
	WaitReason         string     `json:"waitReason"`
	TargetVersion      string     `json:"targetVersion"`
	Message            string     `json:"message"`
	LogTail            string     `json:"logTail"`
	ActiveJob          *ActiveJob `json:"activeJob,omitempty"`
}

// RequestDocument matches <ctrlDir>/request.json enqueued by SystemUpdateHostBridge.java.
type RequestDocument struct {
	RequestID            string `json:"requestId"`
	Action               string `json:"action"`
	TargetVersion        string `json:"targetVersion"`
	ExpectedSHA256       string `json:"expectedSha256"`
	BundleFileName       string `json:"bundleFileName"`
	CreateBackupFirst    bool   `json:"createBackupFirst"`
	WaitForBackupSeconds *int   `json:"waitForBackupSeconds"`
}

// CancelWaitDocument matches <ctrlDir>/cancel-wait.json.
type CancelWaitDocument struct {
	RequestID   string `json:"requestId"`
	RequestedAt string `json:"requestedAt"`
	RequestedBy string `json:"requestedBy"`
}

// ChannelDocument matches <ctrlDir>/channel.json.
type ChannelDocument struct {
	Channel   string `json:"channel"`
	UpdatedAt string `json:"updatedAt"`
	UpdatedBy string `json:"updatedBy"`
}

// CheckResult matches compact `oscar-update check --json` stdout verbatim
// (asserted by tools/test-system-update.sh:171-188).
type CheckResult struct {
	CurrentVersion      string `json:"currentVersion"`
	Channel             string `json:"channel"`
	IsPrerelease        bool   `json:"isPrerelease"`
	LatestVersion       string `json:"latestVersion"`
	UpdateAvailable     bool   `json:"updateAvailable"`
	RequiresGitHubLogin bool   `json:"requiresGitHubLogin"`
	DownloadURL         string `json:"downloadUrl"`
	ExpectedSHA256      string `json:"expectedSha256"`
}

// FallbackStatusSummary is emitted by `update status --json` when <ctrlDir>/status.json
// does not yet exist.
type FallbackStatusSummary struct {
	CurrentVersion   string  `json:"currentVersion"`
	ReleaseChannel   string  `json:"releaseChannel"`
	AgentActive      bool    `json:"agentActive"`
	ReleaseDir       string  `json:"releaseDir"`
	AvailableDiskGiB float64 `json:"availableDiskGib"`
}

// ApplyOptions configures `update apply` / `update upgrade` / `poll-bridge`.
type ApplyOptions struct {
	Channel              string
	Version              string
	FromZip              string
	Staged               bool
	BundleFileName       string
	ExpectedSHA256       string
	BackupFirst          bool
	WaitForBackupSeconds int
	AllowUnsigned        bool
	AllowDowngrade       bool
	CompactVHDX          bool
	Action               string // "cli-apply" | "upgrade-github" | "upgrade-staged"
	RequestID            string
}
