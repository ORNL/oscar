package version

// Build metadata injected at release compile time via -ldflags.
var (
	Version   = "4.6.8"
	Commit    = "none"
	BuildDate = "unknown"
)
