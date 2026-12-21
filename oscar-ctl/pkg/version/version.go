package version

// Build metadata injected at release compile time via -ldflags.
var (
	Version   = "4.5.24"
	Commit    = "none"
	BuildDate = "unknown"
)
